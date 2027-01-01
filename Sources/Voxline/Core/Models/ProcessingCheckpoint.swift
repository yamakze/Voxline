import Foundation

public struct TranscriptionChunkRange: Codable, Hashable, Sendable {
    public let sourceStartMilliseconds: Int64
    public let durationMilliseconds: Int64

    public init(sourceStartMilliseconds: Int64, durationMilliseconds: Int64) {
        self.sourceStartMilliseconds = sourceStartMilliseconds
        self.durationMilliseconds = durationMilliseconds
    }

    func validate(within media: MediaIdentity) throws {
        let (end, overflow) = sourceStartMilliseconds.addingReportingOverflow(durationMilliseconds)
        // Allow +1 ms for the final fractional-millisecond PCM frame produced by AudioExtractor.
        guard !overflow, sourceStartMilliseconds >= 0, durationMilliseconds > 0,
              durationMilliseconds <= 120_000, end <= media.durationMilliseconds + 1 else { throw CheckpointError.invalidRange }
    }
}

/// Completed work is durable through its range, source and the item's editable cues.
public struct TranscriptionChunkCheckpoint: Codable, Equatable, Identifiable, Sendable {
    public enum State: Codable, Equatable, Sendable {
        case pending, running(sourceID: UUID), interrupted
        case completed(sourceID: UUID)
        case failed(reason: String, evidence: TranscriptionEvidence?)
        case skipped(reason: String, evidence: TranscriptionEvidence?)
        case cancelled(evidence: TranscriptionEvidence?)
    }
    public let id: UUID
    public let range: TranscriptionChunkRange
    public internal(set) var state: State
    public var isSkipped: Bool { if case .skipped = state { true } else { false } }
    public var isSettled: Bool { isCompleted || isSkipped }
    public var isCompleted: Bool { if case .completed = state { true } else { false } }
}

public struct TranslationBatchInput: Codable, Equatable, Sendable {
    public let cueID: UUID
    public let sourceText: String
    public let sourceRevision: UInt64
    public let previousTranslation: CueTranslation

    public init(_ cue: SubtitleCue) {
        cueID = cue.id
        sourceText = cue.sourceText
        sourceRevision = cue.sourceRevision
        previousTranslation = cue.translation
    }

    public func matches(_ cue: SubtitleCue) -> Bool {
        cueID == cue.id && sourceText == cue.sourceText && sourceRevision == cue.sourceRevision &&
        previousTranslation == cue.translation
    }
}

public struct TranslationBatchOutput: Codable, Equatable, Sendable {
    public let cueID: UUID
    public let text: String
    public init(cueID: UUID, text: String) { self.cueID = cueID; self.text = text }
}

public struct TranslationBatchCheckpoint: Codable, Equatable, Identifiable, Sendable {
    public enum State: Codable, Equatable, Sendable {
        case pending, running, interrupted, failed(reason: String), cancelled
        case completed
    }
    public let id: UUID
    public let mode: TranslationMode
    public internal(set) var inputs: [TranslationBatchInput]
    public internal(set) var state: State
    public var isCompleted: Bool { if case .completed = state { true } else { false } }

    init(id: UUID, mode: TranslationMode = .translate, inputs: [TranslationBatchInput], state: State) {
        self.id = id
        self.mode = mode
        self.inputs = inputs
        self.state = state
    }

    private enum CodingKeys: String, CodingKey { case id, mode, inputs, state }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        mode = try values.decode(TranslationMode.self, forKey: .mode)
        state = try values.decode(State.self, forKey: .state)
        inputs = state == .completed ? [] : try values.decode([TranslationBatchInput].self, forKey: .inputs)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(mode, forKey: .mode)
        try values.encode(state, forKey: .state)
        if !isCompleted { try values.encode(inputs, forKey: .inputs) }
    }
}

/// An execution-local index; current IDs and inputs are still checked before applying results.
public struct TranslationCheckpointIndex: Sendable {
    private let cuePositions: [UUID: Int]
    private let batchPositions: [UUID: Int]

    public init(item: TaskMediaItem) throws {
        guard let checkpoint = item.checkpoint else { throw CheckpointError.missingCheckpoint }
        cuePositions = try item.cuePositions()
        var positions: [UUID: Int] = [:]
        for (position, batch) in checkpoint.translationBatches.enumerated() {
            guard positions.updateValue(position, forKey: batch.id) == nil else { throw CheckpointError.invalidRecord }
        }
        batchPositions = positions
    }

    public func cuePosition(_ id: UUID, in cues: [SubtitleCue]) -> Int? {
        if let position = cuePositions[id], cues.indices.contains(position), cues[position].id == id { return position }
        // Structural edits can move or remove a cue while an external request is in flight.
        return cues.firstIndex { $0.id == id }
    }

    public func batchPosition(_ id: UUID, in batches: [TranslationBatchCheckpoint]) -> Int? {
        if let position = batchPositions[id], batches.indices.contains(position), batches[position].id == id { return position }
        return batches.firstIndex { $0.id == id }
    }
}

extension MediaProcessingCheckpoint: DecodableWithConfiguration {
    public init(from decoder: any Decoder, configuration: TaskParameters) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        media = try values.decode(MediaIdentity.self, forKey: .media)
        parameters = configuration
        lockedLanguage = try values.decodeIfPresent(String.self, forKey: .lockedLanguage)
        extractionComplete = try values.decode(Bool.self, forKey: .extractionComplete)
        chunks = try values.decode([TranscriptionChunkCheckpoint].self, forKey: .chunks)
        translationBatches = try values.decode([TranslationBatchCheckpoint].self, forKey: .translationBatches)
    }
}

public struct MediaProcessingCheckpoint: Encodable, Equatable, Sendable {
    private enum CodingKeys: CodingKey { case media, extractionComplete, chunks, translationBatches, lockedLanguage }

    public let media: MediaIdentity
    public internal(set) var parameters: TaskParameters
    // A committed prefix cannot stand for the full source.
    public internal(set) var lockedLanguage: String?
    public internal(set) var extractionComplete = true
    public var transcriptionSettled: Bool { extractionComplete && chunks.allSatisfy(\.isSettled) }
    public internal(set) var chunks: [TranscriptionChunkCheckpoint]
    public internal(set) var translationBatches: [TranslationBatchCheckpoint]

    func validate(media currentMedia: MediaIdentity?, cues: [SubtitleCue], status: TaskMediaStatus, subtitleOrigin: ImportedSubtitleOrigin?) throws {
        guard currentMedia != nil else { throw CheckpointError.incompatibleContext }
        try media.validate()
        try parameters.validate()
        guard subtitleOrigin == nil ? !chunks.isEmpty : chunks.isEmpty else { throw CheckpointError.invalidRecord }
        var chunkIDs = Set<UUID>()
        var sourceIDs = Set<UUID>()
        var previousEnd: Int64 = 0
        var runningCount = 0
        for chunk in chunks {
            try chunk.range.validate(within: media)
            // PCM ranges are declared in whole milliseconds; adjacent fractional ranges may share one ms.
            guard chunkIDs.insert(chunk.id).inserted,
                  chunk.range.sourceStartMilliseconds >= previousEnd - 1 else { throw CheckpointError.invalidRecord }
            previousEnd = chunk.range.sourceStartMilliseconds + chunk.range.durationMilliseconds
            switch chunk.state {
            case .pending, .interrupted: break
            case .running(let sourceID):
                runningCount += 1
                guard sourceIDs.insert(sourceID).inserted, status == .running(stage: .transcription) else {
                    throw CheckpointError.invalidRecord
                }
            case .completed(let sourceID):
                guard sourceIDs.insert(sourceID).inserted else { throw CheckpointError.invalidRecord }
            case .failed(let reason, let evidence), .skipped(let reason, let evidence):
                guard !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CheckpointError.invalidRecord }
                if let evidence { try validateEvidence(evidence, range: chunk.range) }
            case .cancelled(let evidence):
                if let evidence {
                    try validateEvidence(evidence, range: chunk.range)
                    guard evidence.outcome == .cancelled else { throw CheckpointError.invalidRecord }
                }
            }
        }
        // Recognition and translation snapshots describe past work, not the editable timeline.
        // Historical translation snapshots may outlive an edit or a later recognition failure.
        let hasSource = transcriptionSettled || chunks.contains(where: \.isSettled)
        var batchIDs = Set<UUID>()
        var activeIDs = Set<UUID>()
        for batch in translationBatches {
            guard let translation = parameters.translation, batch.mode != .polish || translation.supportsRevision,
                  hasSource, batchIDs.insert(batch.id).inserted,
                  batch.isCompleted || !batch.inputs.isEmpty,
                  Set(batch.inputs.map(\.cueID)).count == batch.inputs.count else { throw CheckpointError.invalidRecord }
            for input in batch.inputs {
                guard input.sourceRevision > 0,
                      !input.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CheckpointError.invalidRecord }
                try input.previousTranslation.validate(cueID: input.cueID, sourceRevision: input.sourceRevision)
            }
            switch batch.state {
            case .running:
                runningCount += 1
                guard status == .running(stage: .translation) else { throw CheckpointError.invalidRecord }
                fallthrough
            case .pending, .interrupted:
                for input in batch.inputs {
                    guard activeIDs.insert(input.cueID).inserted else { throw CheckpointError.invalidRecord }
                }
            case .failed(let reason):
                guard !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CheckpointError.invalidRecord }
            case .cancelled: break
            case .completed: break
            }
        }
        guard runningCount <= 1 else { throw CheckpointError.invalidRecord }
        if case .translationPaused = status {
            guard parameters.translation != nil, hasSource,
                  translationBatches.contains(where: { if case .failed = $0.state { true } else { false } }) else {
                throw CheckpointError.incompleteWork
            }
        }
        if status == .completed {
            guard transcriptionSettled,
                  parameters.translation == nil || cues.allSatisfy(\.hasTranslation) else { throw CheckpointError.incompleteWork }
        }
    }

    func validateEvidence(_ evidence: TranscriptionEvidence, range: TranscriptionChunkRange) throws {
        guard evidence.sourceStartMilliseconds == range.sourceStartMilliseconds,
              evidence.durationMilliseconds == range.durationMilliseconds else { throw CheckpointError.incompatibleContext }
        try evidence.settings.validate()
        // Historical evidence retains the configuration used for that recognition attempt.
        if evidence.outcome == .failed {
            guard let reason = evidence.failureReason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CheckpointError.invalidRecord
            }
        }
    }

    func validateOutputs(_ outputs: [TranslationBatchOutput], inputs: [TranslationBatchInput]) throws {
        guard outputs.count == inputs.count, Set(outputs.map(\.cueID)) == Set(inputs.map(\.cueID)),
              outputs.allSatisfy({ !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw CheckpointError.invalidTranslationResult
        }
    }
}

public struct MediaRecoveryPlan: Equatable, Sendable {
    public let transcriptionChunkIDs: [UUID]
    public let translationBatchIDs: [UUID]
    public let outdatedTranslationBatchIDs: [UUID]
    public let untranslatedCueIDs: [UUID]
}

public extension TaskMediaItem {
    mutating func initializeCheckpoint(parameters: TaskParameters, ranges: [TranscriptionChunkRange]) throws {
        guard checkpoint == nil, cues.isEmpty else { throw CheckpointError.existingResults }
        guard let media else { throw TaskValidationError.unassociatedMedia(id) }
        var updated = self
        updated.checkpoint = MediaProcessingCheckpoint(media: media, parameters: parameters,
            chunks: ranges.map { .init(id: UUID(), range: $0, state: .pending) }, translationBatches: [])
        try updated.validate()
        self = updated
    }

    /// Replan unfinished audio without replacing committed recognition or the editable timeline.
    mutating func reconcileTranscriptionChunks(ranges: [TranscriptionChunkRange]) throws {
        var record = try requiredCheckpoint()
        var unfinished: [TranscriptionChunkRange: TranscriptionChunkCheckpoint] = [:]
        for chunk in record.chunks where !chunk.isSettled {
            guard unfinished.updateValue(chunk, forKey: chunk.range) == nil else { throw CheckpointError.invalidRecord }
        }
        record.chunks = record.chunks.filter(\.isSettled) + ranges.map { range in
            unfinished[range] ?? .init(id: UUID(), range: range, state: .pending)
        }
        record.chunks.sort { $0.range.sourceStartMilliseconds < $1.range.sourceStartMilliseconds }
        var updated = self
        updated.checkpoint = record
        try updated.validate()
        self = updated
    }

    mutating func planExtractedAudio(parameters: TaskParameters, ranges: [TranscriptionChunkRange],
                                     through end: Int64) throws -> [TranscriptionChunkCheckpoint] {
        guard let first = ranges.first else { throw CheckpointError.invalidRange }
        if let record = checkpoint {
            guard record.parameters == parameters, let media, record.media.matchesContent(of: media) else {
                throw CheckpointError.incompatibleContext
            }
            let retained = record.chunks.filter { !$0.isSettled &&
                ($0.range.sourceStartMilliseconds >= end ||
                 $0.range.sourceStartMilliseconds + $0.range.durationMilliseconds <= first.sourceStartMilliseconds) }
            try reconcileTranscriptionChunks(ranges: retained.map(\.range) + ranges)
        } else {
            try initializeCheckpoint(parameters: parameters, ranges: ranges)
        }
        checkpoint?.extractionComplete = false
        let requested = Set(ranges)
        return try requiredCheckpoint().chunks.filter { !$0.isSettled && requested.contains($0.range) }
    }

    mutating func finishExtraction(ranges: [TranscriptionChunkRange]) throws {
        try reconcileTranscriptionChunks(ranges: ranges)
        checkpoint?.extractionComplete = true
        try settleProcessingStatus()
    }

    private func validatedChunkIndex(_ chunkID: UUID, in record: MediaProcessingCheckpoint, at position: Int?) throws -> Int {
        guard let media, record.media.matchesContent(of: media) else { throw CheckpointError.incompatibleContext }
        guard let index = position ?? record.chunks.firstIndex(where: { $0.id == chunkID }),
              record.chunks.indices.contains(index), record.chunks[index].id == chunkID else { throw CheckpointError.unknownWork }
        return index
    }

    func inputsMatchCurrentCues(_ inputs: [TranslationBatchInput], using workIndex: TranslationCheckpointIndex) -> Bool {
        inputs.allSatisfy { input in workIndex.cuePosition(input.cueID, in: cues).map { input.matches(cues[$0]) } == true }
    }

    mutating func setTranscriptionSkipped(_ skipped: Bool, for chunk: TranscriptionChunkCheckpoint) throws {
        var record = try requiredCheckpoint()
        guard !isProcessing else { throw CheckpointError.workRunning }
        guard let index = record.chunks.firstIndex(of: chunk) else { throw CheckpointError.staleResult }
        switch (skipped, chunk.state) {
        case (true, .failed(let reason, let evidence)):
            record.chunks[index].state = .skipped(reason: reason, evidence: evidence)
        case (false, .skipped(let reason, let evidence)):
            record.chunks[index].state = .failed(reason: reason, evidence: evidence)
        case (false, .failed): break
        default: throw CheckpointError.unknownWork
        }
        checkpoint = record
        try settleProcessingStatus()
    }

    mutating func beginTranscriptionChunk(_ chunkID: UUID, at position: Int? = nil) throws -> UUID {
        var record = try requiredCheckpoint()
        let index = try validatedChunkIndex(chunkID, in: record, at: position)
        guard !record.chunks[index].isSettled else { throw CheckpointError.alreadyCommitted }
        guard !record.chunks.contains(where: { if case .running = $0.state { true } else { false } }) else { throw CheckpointError.workRunning }
        let sourceID = UUID()
        record.chunks[index].state = .running(sourceID: sourceID)
        checkpoint = record
        status = .running(stage: .transcription)
        return sourceID
    }

    mutating func commitTranscriptionChunk(_ chunkID: UUID, result: SubtitleSegmentationResult, at position: Int? = nil) throws {
        var record = try requiredCheckpoint()
        let index = try validatedChunkIndex(chunkID, in: record, at: position)
        if case .completed(let committed) = record.chunks[index].state {
            guard committed == result.sourceID else { throw CheckpointError.alreadyCommitted }
            return
        }
        guard case .running(let sourceID) = record.chunks[index].state, sourceID == result.sourceID else {
            throw CheckpointError.staleResult
        }
        try record.validateEvidence(result.evidence, range: record.chunks[index].range)
        guard result.evidence.settings == record.parameters.transcription else { throw CheckpointError.staleResult }
        guard result.evidence.outcome == .completed else { throw SubtitleSegmentationError.incompleteTranscription }
        let recognized = result.evidence.segments.map(\.text).joined().precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace }
        let incoming = result.cues
        let subtitled = incoming.map(\.sourceText).joined().precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace }
        guard recognized == subtitled else { throw CheckpointError.invalidRecord }
        if record.parameters.transcription.provider == .whisperKit,
           record.parameters.transcription.languageMode == .automatic, record.lockedLanguage == nil, !incoming.isEmpty {
            record.lockedLanguage = result.evidence.detectedLanguage
        }
        var updated = self
        let previousStart = updated.cues.last?.startMilliseconds
        updated.cues.append(contentsOf: incoming)
        // Sequential chunks append directly; only a recovered earlier range needs reordering.
        if let previousStart, let incomingStart = incoming.first?.startMilliseconds, incomingStart < previousStart {
            updated.cues.sort { $0.startMilliseconds < $1.startMilliseconds }
        }
        record.chunks[index].state = .completed(sourceID: result.sourceID)
        updated.checkpoint = record
        try updated.settleProcessingStatus()
        self = updated
    }

    mutating func recordTranscriptionFailure(_ chunkID: UUID, sourceID: UUID, reason: String,
                                            evidence: TranscriptionEvidence?, at position: Int? = nil) throws {
        var record = try requiredCheckpoint()
        let index = try validatedChunkIndex(chunkID, in: record, at: position)
        guard record.chunks[index].state == .running(sourceID: sourceID) else { throw CheckpointError.staleResult }
        guard !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CheckpointError.invalidRecord }
        if let evidence { try record.validateEvidence(evidence, range: record.chunks[index].range) }
        record.chunks[index].state = .failed(reason: reason, evidence: evidence)
        checkpoint = record
        status = .failed(reason: reason)
    }

    mutating func recordTranscriptionCancellation(_ chunkID: UUID, sourceID: UUID,
                                                 evidence: TranscriptionEvidence? = nil, at position: Int? = nil) throws {
        var record = try requiredCheckpoint()
        let index = try validatedChunkIndex(chunkID, in: record, at: position)
        guard record.chunks[index].state == .running(sourceID: sourceID) else { throw CheckpointError.staleResult }
        if let evidence {
            try record.validateEvidence(evidence, range: record.chunks[index].range)
            guard evidence.outcome == .cancelled else { throw CheckpointError.invalidRecord }
        }
        record.chunks[index].state = .cancelled(evidence: evidence)
        checkpoint = record
        status = .cancelled
    }

    /// Prepare a complete plan with one cue index and one recovery scan.
    mutating func prepareTranslationBatches(mode: TranslationMode = .translate, replacing selection: [UUID]? = nil,
                                            _ planBatches: (MediaRecoveryPlan) throws -> [[UUID]]) throws -> [UUID] {
        var record = try requiredCheckpoint()
        guard record.parameters.translation != nil else { throw CheckpointError.incompleteWork }
        guard mode != .polish || record.parameters.translation?.supportsRevision == true else {
            throw CheckpointError.incompatibleContext
        }
        let positions = try cuePositions()
        let replacing = Set(selection ?? [])
        if selection != nil {
            guard record.transcriptionSettled else { throw CheckpointError.incompleteWork }
            guard !record.translationBatches.contains(where: { $0.state == .running }) else { throw CheckpointError.workRunning }
        }
        let (plan, reserved) = recoveryPlan(&record, positions: positions, replacing: replacing)
        let cueIDBatches = try planBatches(plan)
        let stable = record.transcriptionSettled ? nil : Set(plan.untranslatedCueIDs)
        var requested = Set<UUID>()
        var added: [TranslationBatchCheckpoint] = []
        for ids in cueIDBatches {
            guard !ids.isEmpty else { throw CheckpointError.invalidTranslationResult }
            let inputs = try ids.map { id -> TranslationBatchInput in
                guard stable?.contains(id) != false else { throw CheckpointError.incompleteWork }
                guard requested.insert(id).inserted else { throw CheckpointError.invalidTranslationResult }
                guard !reserved.contains(id) else { throw CheckpointError.workRunning }
                guard let position = positions[id] else { throw CheckpointError.unknownWork }
                return TranslationBatchInput(cues[position])
            }
            added.append(.init(id: UUID(), mode: mode, inputs: inputs, state: .pending))
        }
        guard selection == nil || replacing == requested else { throw CheckpointError.invalidTranslationResult }
        let outdated = Set(plan.outdatedTranslationBatchIDs)
        record.translationBatches.removeAll { outdated.contains($0.id) }
        // A new explicit pass replaces completed history, never active recovery snapshots.
        if !added.isEmpty && plan.translationBatchIDs.isEmpty && status == .completed {
            record.translationBatches.removeAll { $0.isCompleted }
        }
        record.translationBatches.append(contentsOf: added)
        checkpoint = record
        if !added.isEmpty, !record.translationBatches.contains(where: { $0.state == .running }) { status = .pending }
        return added.map(\.id)
    }

    /// Replace one unsuccessful request with two durable, independently committable snapshots.
    mutating func splitTranslationBatch(_ batchID: UUID, using workIndex: TranslationCheckpointIndex? = nil) throws -> [UUID] {
        var record = try requiredCheckpoint()
        let workIndex = try workIndex ?? TranslationCheckpointIndex(item: self)
        guard let index = workIndex.batchPosition(batchID, in: record.translationBatches) else { throw CheckpointError.unknownWork }
        let batch = record.translationBatches[index]
        guard batch.state == .running else { throw CheckpointError.staleResult }
        guard batch.inputs.count > 1 else { throw CheckpointError.invalidTranslationResult }
        guard inputsMatchCurrentCues(batch.inputs, using: workIndex) else { throw CheckpointError.editedCue }
        let middle = batch.inputs.count / 2
        let children = [
            TranslationBatchCheckpoint(id: UUID(), mode: batch.mode, inputs: Array(batch.inputs[..<middle]), state: .pending),
            TranslationBatchCheckpoint(id: UUID(), mode: batch.mode, inputs: Array(batch.inputs[middle...]), state: .pending)
        ]
        record.translationBatches.replaceSubrange(index...index, with: children)
        checkpoint = record
        return children.map(\.id)
    }

    @discardableResult
    mutating func beginTranslationBatch(_ batchID: UUID, using workIndex: TranslationCheckpointIndex? = nil) throws -> TranslationBatchCheckpoint {
        var record = try requiredCheckpoint()
        let workIndex = try workIndex ?? TranslationCheckpointIndex(item: self)
        guard let index = workIndex.batchPosition(batchID, in: record.translationBatches) else { throw CheckpointError.unknownWork }
        guard !record.translationBatches[index].isCompleted else { throw CheckpointError.alreadyCommitted }
        guard !record.translationBatches.contains(where: { $0.state == .running }) else { throw CheckpointError.workRunning }
        guard inputsMatchCurrentCues(record.translationBatches[index].inputs, using: workIndex) else { throw CheckpointError.editedCue }
        record.translationBatches[index].state = .running
        checkpoint = record
        status = .running(stage: .translation)
        return record.translationBatches[index]
    }

    mutating func commitTranslationBatch(_ batchID: UUID, outputs: [TranslationBatchOutput],
                                        using workIndex: TranslationCheckpointIndex? = nil) throws {
        var record = try requiredCheckpoint()
        let workIndex = try workIndex ?? TranslationCheckpointIndex(item: self)
        guard let index = workIndex.batchPosition(batchID, in: record.translationBatches) else { throw CheckpointError.unknownWork }
        let batch = record.translationBatches[index]
        // An already committed request cannot apply again or replace subsequent manual edits.
        if batch.isCompleted { return }
        guard batch.state == .running else { throw CheckpointError.staleResult }
        try record.validateOutputs(outputs, inputs: batch.inputs)
        guard inputsMatchCurrentCues(batch.inputs, using: workIndex) else { throw CheckpointError.editedCue }
        var updated = self
        for output in outputs {
            guard let cueIndex = workIndex.cuePosition(output.cueID, in: cues) else { throw CheckpointError.unknownWork }
            updated.cues[cueIndex].translation = .succeeded(text: output.text, sourceRevision: updated.cues[cueIndex].sourceRevision)
        }
        record.translationBatches[index].state = .completed
        record.translationBatches[index].inputs = []
        updated.checkpoint = record
        try updated.settleProcessingStatus(using: workIndex)
        // Only text and this batch changed; full document validation belongs to persistence.
        self = updated
    }

    /// Reconcile durable work after a successful commit without losing an active execution stage.
    mutating func settleProcessingStatus(using workIndex: TranslationCheckpointIndex? = nil) throws {
        let record = try requiredCheckpoint()
        var failure: String?
        var cancelled = false
        var interrupted = false
        var unfinished = !record.extractionComplete
        for chunk in record.chunks {
            switch chunk.state {
            case .failed(let reason, _): if failure == nil { failure = reason }
            case .cancelled: cancelled = true
            case .interrupted: interrupted = true
            case .pending, .running: unfinished = true
            case .completed, .skipped: break
            }
        }
        if let failure { status = .failed(reason: failure); return }
        if cancelled { status = .cancelled; return }
        if interrupted { status = .interrupted(stage: .transcription); return }
        if unfinished {
            status = .pending
            return
        }
        let availability = subtitleAvailability(translationEnabled: record.parameters.translation != nil)
        guard !record.translationBatches.isEmpty else { status = availability; return }
        let workIndex = try workIndex ?? TranslationCheckpointIndex(item: self)
        var pending = false
        for batch in record.translationBatches where !batch.isCompleted {
            switch batch.state {
            case .pending, .running: pending = true
            case .failed, .cancelled, .interrupted:
                guard inputsMatchCurrentCues(batch.inputs, using: workIndex) else { continue }
                switch batch.state {
                case .failed(let reason): if failure == nil { failure = reason }
                case .cancelled: cancelled = true
                case .interrupted: interrupted = true
                default: break
                }
            case .completed: break
            }
        }
        if let failure { status = .failed(reason: failure) }
        else if cancelled { status = .cancelled }
        else if interrupted { status = .interrupted(stage: .translation) }
        else if pending { status = status == .running(stage: .translation) ? .running(stage: .translation) : .pending }
        else { status = availability }
    }

    mutating func recordTranslationFailure(_ batchID: UUID, reason: String, pauseForRetry: Bool = false) throws {
        var record = try requiredCheckpoint()
        guard let index = record.translationBatches.firstIndex(where: { $0.id == batchID }) else { throw CheckpointError.unknownWork }
        guard record.translationBatches[index].state == .running else { throw CheckpointError.staleResult }
        guard !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CheckpointError.invalidRecord }
        record.translationBatches[index].state = .failed(reason: reason)
        checkpoint = record
        status = pauseForRetry ? .translationPaused(reason: reason) : .failed(reason: reason)
    }

    mutating func recordTranslationCancellation(_ batchID: UUID) throws {
        var record = try requiredCheckpoint()
        guard let index = record.translationBatches.firstIndex(where: { $0.id == batchID }) else { throw CheckpointError.unknownWork }
        guard record.translationBatches[index].state == .running else { throw CheckpointError.staleResult }
        record.translationBatches[index].state = .cancelled
        checkpoint = record
        status = .cancelled
    }

    func recoveryPlan(media: MediaIdentity, parameters: TaskParameters, ranges: [TranscriptionChunkRange]) throws -> MediaRecoveryPlan {
        var record = try requiredCheckpoint()
        guard record.media.matchesContent(of: media), record.parameters == parameters,
              record.chunks.map(\.range) == ranges else { throw CheckpointError.incompatibleContext }
        return try recoveryPlan(&record, positions: cuePositions()).plan
    }

    private func recoveryPlan(_ record: inout MediaProcessingCheckpoint, positions: [UUID: Int], replacing selection: Set<UUID> = [])
        -> (plan: MediaRecoveryPlan, reserved: Set<UUID>) {
        var reusable: [UUID] = []
        var outdated: [UUID] = []
        var reserved = Set<UUID>()
        for index in record.translationBatches.indices where !record.translationBatches[index].isCompleted {
            // A new revision supersedes only its targets. Preserve the mode and retry state
            // of unchanged neighbors, even when a structural edit removed another input.
            if record.translationBatches[index].state != .running {
                record.translationBatches[index].inputs.removeAll { input in
                    guard !selection.contains(input.cueID), let position = positions[input.cueID] else { return true }
                    return !input.matches(cues[position])
                }
            }
            let batch = record.translationBatches[index]
            if batch.inputs.isEmpty { outdated.append(batch.id) }
            else {
                reusable.append(batch.id)
                reserved.formUnion(batch.inputs.map(\.cueID))
            }
        }
        // A failed or unplanned range ends the stable prefix. Keep two following cues for context.
        let eligible: ArraySlice<SubtitleCue>
        if record.transcriptionSettled { eligible = cues[...] }
        else if let last = record.chunks.prefix(while: \.isSettled).last {
            let end = last.range.sourceStartMilliseconds + last.range.durationMilliseconds
            eligible = cues.prefix(while: { $0.endMilliseconds <= end }).dropLast(2)
        } else { eligible = [] }
        return (MediaRecoveryPlan(transcriptionChunkIDs: record.chunks.filter { !$0.isSettled }.map(\.id),
            translationBatchIDs: reusable, outdatedTranslationBatchIDs: outdated,
            untranslatedCueIDs: record.parameters.translation != nil ?
                eligible.filter { !$0.hasTranslation && !reserved.contains($0.id) }.map(\.id) : []), reserved)
    }

    internal mutating func interruptCheckpointWork() {
        guard var record = checkpoint else { return }
        for index in record.chunks.indices {
            if case .running = record.chunks[index].state { record.chunks[index].state = .interrupted }
        }
        for index in record.translationBatches.indices {
            if record.translationBatches[index].state == .running { record.translationBatches[index].state = .interrupted }
        }
        checkpoint = record
    }

    fileprivate func cuePositions() throws -> [UUID: Int] {
        var positions: [UUID: Int] = [:]
        positions.reserveCapacity(cues.count)
        for (index, cue) in cues.enumerated() {
            guard positions.updateValue(index, forKey: cue.id) == nil else { throw DomainValidationError.duplicateCue(cue.id) }
        }
        return positions
    }

    private func requiredCheckpoint() throws -> MediaProcessingCheckpoint {
        guard let checkpoint else { throw CheckpointError.missingCheckpoint }
        return checkpoint
    }
}

public enum CheckpointError: Error, LocalizedError, Equatable {
    case missingCheckpoint, incompatibleContext, invalidRange, invalidRecord, unknownWork, taskUnavailable
    case existingResults, alreadyCommitted, workRunning, staleResult, editedCue, invalidTranslationResult, incompleteWork
    public var errorDescription: String? {
        switch self {
        case .missingCheckpoint: String(localized: "没有可恢复的处理成果。", bundle: voxlineLocalizationBundle)
        case .incompatibleContext: String(localized: "处理输入已变更，无法继续上次识别。", bundle: voxlineLocalizationBundle)
        case .invalidRange: String(localized: "识别时间超出媒体范围。", bundle: voxlineLocalizationBundle)
        case .invalidRecord: String(localized: "处理检查点损坏或与字幕成果不一致。", bundle: voxlineLocalizationBundle)
        case .unknownWork: String(localized: "找不到对应的处理成果。", bundle: voxlineLocalizationBundle)
        case .taskUnavailable: String(localized: "任务已关闭、删除或无法读取，未提交处理结果。", bundle: voxlineLocalizationBundle)
        case .existingResults: String(localized: "已有字幕成果或当前译文，请明确选择重跑或重译。", bundle: voxlineLocalizationBundle)
        case .alreadyCommitted: String(localized: "该工作已提交，不能用不同结果替换已有成果。", bundle: voxlineLocalizationBundle)
        case .workRunning: String(localized: "当前处理尚未结束。", bundle: voxlineLocalizationBundle)
        case .staleResult: String(localized: "结果不属于当前运行，未提交。", bundle: voxlineLocalizationBundle)
        case .editedCue: String(localized: "字幕已修改，本次结果未覆盖编辑。", bundle: voxlineLocalizationBundle)
        case .invalidTranslationResult: String(localized: "翻译结果缺失或格式无效，本批次未保存。", bundle: voxlineLocalizationBundle)
        case .incompleteWork: String(localized: "处理尚未完整提交，不能开始翻译或标记完成。", bundle: voxlineLocalizationBundle)
        }
    }
}
