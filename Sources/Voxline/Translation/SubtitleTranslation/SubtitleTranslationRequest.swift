import Foundation
import VoxlineCore

public struct TranslationContextCue: Codable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let translation: String?
    public let speaker: String?

    public init(cue: SubtitleCue, includeTranslation: Bool = false) {
        id = cue.id
        text = cue.sourceText
        if includeTranslation, case .succeeded(let translated, _) = cue.translation {
            translation = translated
        } else {
            translation = nil
        }
        speaker = cue.speaker
    }
}

public struct TranslationTargetCue: Codable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let durationSec: Double
    public let speaker: String?
    public let draft: String?
    public let issues: [String]?

    init(cue: SubtitleCue, mode: TranslationMode, issues: [SubtitleQualityIssue] = []) {
        id = cue.id
        text = cue.sourceText
        let seconds = Double(cue.endMilliseconds - cue.startMilliseconds) / 1000.0
        durationSec = (seconds * 10).rounded() / 10
        speaker = cue.speaker
        if mode == .polish, case .succeeded(let current, _) = cue.translation {
            draft = current
        } else {
            draft = nil
        }
        let hints = issues.map(\.promptHint)
        self.issues = mode == .polish && !hints.isEmpty ? hints : nil
    }
}

public struct SubtitleTranslationRequest: Sendable {
    public let inputs: [TranslationBatchInput]
    public let targets: [TranslationTargetCue]
    public let contextBefore: [TranslationContextCue]
    public let contextAfter: [TranslationContextCue]
    public let brief: TranslationBrief?
    public let mode: TranslationMode

    /// Unified initializer; pass an operation-local `cuePosition` lookup when building multiple batches.
    public init(inputs: [TranslationBatchInput], cues: [SubtitleCue], brief: TranslationBrief? = nil,
                mode: TranslationMode = .translate,
                cuePosition: ((UUID) -> Int?)? = nil) throws {
        guard !inputs.isEmpty, Set(inputs.map(\.cueID)).count == inputs.count else {
            throw SubtitleTranslationError.invalidRequest
        }
        let lookup: (UUID) -> Int?
        if let cuePosition {
            lookup = cuePosition
        } else {
            let positions = Dictionary(cues.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
            guard positions.count == cues.count else { throw SubtitleTranslationError.invalidRequest }
            lookup = { positions[$0] }
        }
        let inspector = mode == .polish ? SubtitleQualityInspector(glossary: brief?.glossary ?? []) : nil
        var minPos = Int.max
        var maxPos = Int.min
        var builtTargets: [TranslationTargetCue] = []
        builtTargets.reserveCapacity(inputs.count)
        for input in inputs {
            guard let pos = lookup(input.cueID), cues.indices.contains(pos), input.matches(cues[pos]) else {
                throw SubtitleTranslationError.invalidRequest
            }
            if pos < minPos { minPos = pos }
            if pos > maxPos { maxPos = pos }
            builtTargets.append(TranslationTargetCue(cue: cues[pos], mode: mode, issues: inspector?.inspect(cues[pos]) ?? []))
        }
        self.inputs = inputs
        self.targets = builtTargets
        self.brief = brief?.isEmpty == true ? nil : brief
        self.mode = mode
        contextBefore = cues[max(0, minPos - 2)..<minPos].map { TranslationContextCue(cue: $0, includeTranslation: true) }
        contextAfter = cues[(maxPos + 1)..<min(cues.count, maxPos + 3)].map { TranslationContextCue(cue: $0, includeTranslation: false) }
    }

    fileprivate struct Payload: Encodable {
        let targetLanguage: String
        let brief: TranslationBrief?
        let contextBefore: [TranslationContextCue]
        let subtitles: [TranslationTargetCue]
        let contextAfter: [TranslationContextCue]
    }

    func payload(targetLanguage: String) throws -> Data {
        var activeBrief = brief
        var before = contextBefore
        var after = contextAfter
        let encoder = JSONEncoder()
        var data = try encoder.encode(Payload(targetLanguage: targetLanguage, brief: activeBrief,
            contextBefore: before, subtitles: targets, contextAfter: after))
        // If a split child gains neighboring context that crosses the payload ceiling, shed outer context first.
        while data.count > SubtitleTranslationBatchPlanner.maximumPayloadBytes && (!before.isEmpty || !after.isEmpty) {
            if after.count >= before.count, !after.isEmpty { after.removeLast() }
            else if !before.isEmpty { before.removeFirst() }
            data = try encoder.encode(Payload(targetLanguage: targetLanguage, brief: activeBrief,
                contextBefore: before, subtitles: targets, contextAfter: after))
        }
        if data.count > SubtitleTranslationBatchPlanner.maximumPayloadBytes, var trimmed = activeBrief {
            trimmed.styleNotes = nil
            trimmed.synopsis = ""
            activeBrief = trimmed.isEmpty ? nil : trimmed
            data = try encoder.encode(Payload(targetLanguage: targetLanguage, brief: activeBrief,
                contextBefore: before, subtitles: targets, contextAfter: after))
        }
        return data
    }
}

public enum SubtitleTranslationBatchPlanner {
    public static let maximumPayloadBytes = 16_000

    /// Bounded UTF-8 input, including brief and two neighboring cues on either side.
    public static func batches(cues: [SubtitleCue], pendingIDs: [UUID], targetLanguage: String,
                               batchSize: Int = TranslationSettings.defaultBatchSize,
                               brief: TranslationBrief? = nil, mode: TranslationMode = .translate) throws -> [[UUID]] {
        guard batchSize > 0 else { throw DomainValidationError.invalidTranslationBatchSize }
        let cueIDs = Set(cues.map(\.id))
        let pending = Set(pendingIDs)
        guard cueIDs.count == cues.count, pending.count == pendingIDs.count,
              pending.isSubset(of: cueIDs) else { throw SubtitleTranslationError.invalidRequest }
        guard !pending.isEmpty else { return [] }
        let effectiveBrief = brief?.isEmpty == true ? nil : brief
        let encoder = JSONEncoder()
        let envelopeBytes = try encoder.encode(SubtitleTranslationRequest.Payload(targetLanguage: targetLanguage,
            brief: effectiveBrief, contextBefore: [], subtitles: [], contextAfter: [])).count
        let inspector = mode == .polish ? SubtitleQualityInspector(glossary: brief?.glossary ?? []) : nil
        var beforeBytesCache = [Int?](repeating: nil, count: cues.count)
        var afterBytesCache = [Int?](repeating: nil, count: cues.count)

        func beforeBytes(at position: Int) throws -> Int {
            if let cached = beforeBytesCache[position] { return cached }
            let bytes = try encoder.encode(TranslationContextCue(cue: cues[position], includeTranslation: true)).count
            beforeBytesCache[position] = bytes
            return bytes
        }
        func afterBytes(at position: Int) throws -> Int {
            if let cached = afterBytesCache[position] { return cached }
            let bytes = try encoder.encode(TranslationContextCue(cue: cues[position], includeTranslation: false)).count
            afterBytesCache[position] = bytes
            return bytes
        }
        func contextBeforeSize(_ range: Range<Int>) throws -> Int {
            var bytes = max(0, range.count - 1)
            for position in range { bytes += try beforeBytes(at: position) }
            return bytes
        }
        func contextAfterSize(_ range: Range<Int>) throws -> Int {
            var bytes = max(0, range.count - 1)
            for position in range { bytes += try afterBytes(at: position) }
            return bytes
        }

        var result: [[UUID]] = []
        var current: [UUID] = []
        var first = 0
        var subtitleBytes = 0
        for (position, cue) in cues.enumerated() where pending.contains(cue.id) {
            if current.isEmpty { first = position }
            let target = TranslationTargetCue(cue: cue, mode: mode, issues: inspector?.inspect(cue) ?? [])
            let cueBytes = try encoder.encode(target).count
            let before = try contextBeforeSize(max(0, first - 2)..<first)
            let after = try contextAfterSize((position + 1)..<min(cues.count, position + 3))
            let bytes = envelopeBytes + before + subtitleBytes + cueBytes + current.count + after
            if current.count == batchSize || bytes > maximumPayloadBytes {
                if !current.isEmpty { result.append(current) }
                current = []
                first = position
                subtitleBytes = 0
                if try envelopeBytes + contextBeforeSize(max(0, position - 2)..<position) + cueBytes + after > maximumPayloadBytes {
                    // Only oversized singletons need the same context shedding as dispatched requests.
                    let single = try SubtitleTranslationRequest(inputs: [.init(cue)], cues: cues, brief: brief,
                                                               mode: mode, cuePosition: { _ in position })
                    guard try single.payload(targetLanguage: targetLanguage).count <= maximumPayloadBytes else {
                        throw SubtitleTranslationError.requestTooLarge
                    }
                }
            }
            current.append(cue.id)
            subtitleBytes += cueBytes
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
