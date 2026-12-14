import Foundation
import Observation
import VoxlineCore
import VoxlineMedia
import VoxlineTranslation

@Observable
@MainActor
public final class TaskProcessingQueue {
    private let library: TaskLibrary
    private let pipeline: any MediaTranscriptionPipeline
    private let translationPipeline: any SubtitleTranslationPipeline
    private let retrySleep: @Sendable (Duration) async throws -> Void
    private let retryJitter: @Sendable () -> Double
    private var worker: Task<Void, Never>?
    private var mediaWork: Task<Void, any Error>?
    private var queuedIDs = Set<UUID>()
    private var cancelledIDs: Set<UUID> = []
    private var forcedChunkID: UUID?
    private var stopRequested = false
    private var progressID: UUID?
    public private(set) var taskID: UUID?
    public private(set) var mediaID: UUID?
    public private(set) var isCancelling = false
    public private(set) var progressText: String?
    public private(set) var extractionFraction: Double?
    public struct TaskFailure: Equatable, Sendable {
        public let taskID: UUID
        public let message: String
    }

    public private(set) var taskFailure: TaskFailure?
    public private(set) var publicationErrorMessage: String?
    public var errorMessage: String? { taskFailure?.message ?? publicationErrorMessage }

    public func errorMessage(for taskID: UUID) -> String? {
        taskFailure.flatMap { $0.taskID == taskID ? $0.message : nil }
    }
    public private(set) var translationRetryWait: TranslationRetryWait?
    @ObservationIgnored public var onFinish: (@MainActor () -> Void)?

    public init(library: TaskLibrary, pipeline: any MediaTranscriptionPipeline = ConfiguredMediaTranscriptionPipeline(),
         translationPipeline: any SubtitleTranslationPipeline,
         retrySleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         retryJitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }) {
        self.library = library
        self.pipeline = pipeline
        self.translationPipeline = translationPipeline
        self.retrySleep = retrySleep
        self.retryJitter = retryJitter
    }

    public func start(taskID: UUID, mediaID: UUID? = nil) throws {
        guard worker == nil else { throw QueueError.busy }
        guard let task = library.task(for: taskID) else { throw CheckpointError.taskUnavailable }
        guard !task.items.isEmpty else { throw QueueError.unavailable(String(localized: "请先添加本地音视频。", bundle: voxlineLocalizationBundle)) }
        let candidates = task.items.filter { item in
            (mediaID == nil || item.id == mediaID) && item.canResumeProcessing
        }
        guard !candidates.isEmpty else { throw QueueError.noWork }
        let ids = candidates.map(\.id)
        let selectedIDs = Set(ids)
        try library.commitCheckpoint(taskID: taskID) { current in
            for index in current.items.indices where selectedIDs.contains(current.items[index].id) {
                if case .running = current.items[index].status { throw CheckpointError.workRunning }
                current.items[index].status = .pending
            }
            if current.startedAt == nil { try current.recordStart() }
        }
        beginRun(taskID: taskID, parameters: task.parameters, mediaIDs: ids)
    }

    public func skipTranscription(taskID: UUID, mediaID: UUID, chunk: TranscriptionChunkCheckpoint) throws {
        guard worker == nil else { throw QueueError.busy }
        let status = try updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) {
            try $0.setTranscriptionSkipped(true, for: chunk)
            return $0.status
        }
        if status == .needsTranslation || status == .pending { try start(taskID: taskID, mediaID: mediaID) }
    }

    public func retryTranscription(taskID: UUID, mediaID: UUID, chunk: TranscriptionChunkCheckpoint) throws {
        guard worker == nil else { throw QueueError.busy }
        guard let task = library.task(for: taskID) else { throw CheckpointError.taskUnavailable }
        try updateMedia(taskID: taskID, mediaID: mediaID) {
            try $0.setTranscriptionSkipped(false, for: chunk)
            $0.status = .pending
        }
        forcedChunkID = chunk.id
        beginRun(taskID: taskID, parameters: task.parameters, mediaIDs: [mediaID])
    }

    public func isScheduled(mediaID: UUID) -> Bool {
        (queuedIDs.contains(mediaID) || self.mediaID == mediaID) && !cancelledIDs.contains(mediaID)
    }

    /// Cancellation keeps the worker occupied until the actual extraction/inference has returned.
    public func cancel(mediaID requestedID: UUID? = nil) throws {
        guard let taskID else { return }
        if let requestedID {
            guard queuedIDs.contains(requestedID) || requestedID == mediaID else { throw CheckpointError.unknownWork }
            if requestedID == mediaID {
                cancelledIDs.insert(requestedID)
                isCancelling = true
                mediaWork?.cancel()
            } else {
                try updateMedia(taskID: taskID, mediaID: requestedID, publishingImmediately: true) { $0.status = .cancelled }
                cancelledIDs.insert(requestedID)
            }
        } else {
            // Stop actual work even when persisting cancellation fails (including OS expiration).
            stopRequested = true
            isCancelling = true
            mediaWork?.cancel()
            do {
                try library.commitCheckpoint(taskID: taskID, publishingImmediately: true) { task in
                    for index in task.items.indices where queuedIDs.contains(task.items[index].id) &&
                        task.items[index].id != mediaID && task.items[index].status != .completed {
                        task.items[index].status = .cancelled
                    }
                }
            } catch {
                taskFailure = TaskFailure(taskID: taskID,
                    message: String(localized: "取消状态保存失败：\(error.localizedDescription)", bundle: voxlineLocalizationBundle))
                throw error
            }
        }
    }

    public func waitUntilIdle() async { await worker?.value }

    public func startRetranslation(taskID: UUID, mediaID: UUID, cueIDs: [UUID]) throws {
        guard worker == nil else { throw QueueError.busy }
        guard let task = library.task(for: taskID),
              let item = task.items.first(where: { $0.id == mediaID }),
              let settings = task.parameters.translation else {
            throw QueueError.unavailable(String(localized: "本次任务未配置翻译服务，请使用启用翻译的任务。", bundle: voxlineLocalizationBundle))
        }
        guard let checkpoint = item.checkpoint, item.hasSourceSubtitles else {
            throw QueueError.unavailable(String(localized: "请先完成本次任务的转写，再重译字幕。", bundle: voxlineLocalizationBundle))
        }
        let recovery = try item.recoveryPlan(media: checkpoint.media, parameters: task.parameters, ranges: checkpoint.chunks.map(\.range))
        guard recovery.translationBatchIDs.isEmpty else {
            throw QueueError.unavailable(String(localized: "存在未完成的翻译批次，请先在队列中继续或重试。", bundle: voxlineLocalizationBundle))
        }
        let selected = Set(cueIDs)
        guard !selected.isEmpty, selected.count == cueIDs.count,
              selected.isSubset(of: Set(item.cues.map(\.id))) else { throw QueueError.noWork }
        let batches = try SubtitleTranslationBatchPlanner.batches(cues: item.cues, pendingIDs: cueIDs, targetLanguage: settings.targetLanguage, batchSize: settings.batchSize)
        let batchIDs = try updateMedia(taskID: taskID, mediaID: mediaID) { current in
            try current.prepareTranslationBatches(cueIDBatches: batches)
        }
        beginRun(taskID: taskID, parameters: task.parameters, mediaIDs: [mediaID], translationBatchIDs: batchIDs)
    }

    /// Both entry points acquire the same execution lifetime after their checkpoint is saved.
    private func beginRun(taskID: UUID, parameters: TaskParameters, mediaIDs: [UUID], translationBatchIDs: [UUID]? = nil) {
        self.taskID = taskID
        library.protectedTaskID = taskID
        queuedIDs = Set(mediaIDs)
        cancelledIDs = []
        stopRequested = false
        isCancelling = false
        taskFailure = nil
        publicationErrorMessage = nil
        worker = Task { await self.consume(taskID: taskID, parameters: parameters, mediaIDs: mediaIDs, translationBatchIDs: translationBatchIDs) }
    }

    private func consume(taskID: UUID, parameters: TaskParameters, mediaIDs: [UUID], translationBatchIDs: [UUID]? = nil) async {
        for id in mediaIDs {
            queuedIDs.remove(id)
            if stopRequested { break }
            if cancelledIDs.contains(id) { continue }
            mediaID = id
            isCancelling = false
            let operation = Task {
                if let translationBatchIDs {
                    guard let settings = parameters.translation else { throw QueueError.unavailable(String(localized: "本次任务未配置翻译服务。", bundle: voxlineLocalizationBundle)) }
                    try await self.translateBatches(taskID: taskID, mediaID: id, settings: settings, batchIDs: translationBatchIDs)
                } else {
                    try await self.transcribeMedia(taskID: taskID, mediaID: id, parameters: parameters)
                }
            }
            mediaWork = operation
            do { try await operation.value }
            catch {
                // Provider failures are persisted inside transcribeMedia. An escaped failure is a
                // checkpoint/storage error: stop scheduling, preserve edits, and expose recovery.
                let stoppedReason = String(localized: "队列停止，未提交的工作需要恢复：\(error.localizedDescription)", bundle: voxlineLocalizationBundle)
                taskFailure = TaskFailure(taskID: taskID, message: stoppedReason)
                if var interrupted = library.task(for: taskID) {
                    interrupted.interruptRunningItems()
                    library.register(interrupted, at: library.url(for: taskID))
                    do { try library.save(interrupted) }
                    catch {
                        taskFailure = TaskFailure(taskID: taskID,
                            message: stoppedReason + String(localized: " 中断状态仅保留在内存，保存失败：\(error.localizedDescription)", bundle: voxlineLocalizationBundle))
                    }
                }
                break
            }
            // The library publishes durable checkpoints on its timer. Flush once when this run ends.
            mediaWork = nil
            progressID = nil
        }
        do {
            try await library.publishSharedCheckpointsAsync()
            publicationErrorMessage = nil
        } catch { publicationErrorMessage = library.errorMessage ?? error.localizedDescription }
        progressID = nil
        progressText = nil
        extractionFraction = nil
        mediaWork = nil
        mediaID = nil
        self.taskID = nil
        library.protectedTaskID = nil
        worker = nil
        forcedChunkID = nil
        queuedIDs = []
        cancelledIDs = []
        isCancelling = false
        onFinish?()
    }

    private func transcribeMedia(taskID: UUID, mediaID: UUID, parameters: TaskParameters) async throws {
        guard let item = library.task(for: taskID)?.items.first(where: { $0.id == mediaID }),
              let media = item.media else { throw CheckpointError.taskUnavailable }
        if item.hasSourceSubtitles {
            if let translation = parameters.translation {
                try await translateMedia(taskID: taskID, mediaID: mediaID, settings: translation)
            } else {
                try await updateMedia(taskID: taskID, mediaID: mediaID) { $0.status = .completed }
            }
            return
        }
        try await updateMedia(taskID: taskID, mediaID: mediaID) { $0.status = .running(stage: .audioExtraction) }
        let extractionID = UUID()
        progressID = extractionID
        progressText = String(localized: "正在检查与提取音频", bundle: voxlineLocalizationBundle)
        extractionFraction = nil
        // The producer may prepare one more PCM block while the current block is recognized.
        let (stream, output) = AudioBatchStream.makeStream()
        let target = forcedChunkID.flatMap { id in item.checkpoint?.chunks.first { $0.id == id } }
        async let producer: Void = pipeline.produceAudio(item: item, settings: parameters.transcription, target: target?.range, output: output) { progress in
            Task { @MainActor in
                guard self.progressID == extractionID else { return }
                switch progress {
                case .extracting(let fraction):
                    self.extractionFraction = fraction
                    self.progressText = String(localized: "正在提取音频", bundle: voxlineLocalizationBundle)
                case .cacheInvalidated: self.progressText = String(localized: "正在提取音频", bundle: voxlineLocalizationBundle)
                }
            }
        }
        async let warmup: Void = pipeline.prewarm(parameters.transcription)
        var iterator = stream.makeAsyncIterator()
        var planned: [TranscriptionChunkRange] = []
        var firstBlock = true
        var translationFailure: TaskMediaStatus?
        defer { extractionFraction = nil; progressID = nil }
        while true {
            let audio: [TranscriptionAudio]
            do {
                guard let (batch, accepted) = try await iterator.next() else {
                    try Task.checkCancellation()
                    if firstBlock, target != nil { throw CheckpointError.invalidRange }
                    break
                }
                accepted.finish()
                try Task.checkCancellation()
                // Start immediately, then pair full-length uploads. Audio Chat already supplies many slices.
                if !firstBlock, parameters.transcription.scheduling.extractionBlocks == 2,
                   let (next, signal) = try await iterator.next() {
                    signal.finish()
                    audio = batch + next
                } else { audio = batch }
                firstBlock = false
            } catch {
                try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) {
                    $0.status = Task.isCancelled || error is CancellationError ? .cancelled : .failed(reason: error.localizedDescription)
                }
                return
            }
            if progressID == extractionID {
                progressID = nil
                extractionFraction = nil
                progressText = String(localized: "正在准备转写", bundle: voxlineLocalizationBundle)
                await warmup
            }
            if let target {
                guard try await recognize(taskID: taskID, mediaID: mediaID, media: media, parameters: parameters,
                                          work: [target], audio: audio, prefetched: [:]) else { return }
                continue
            }
            let ranges = audio.map { TranscriptionChunkRange(sourceStartMilliseconds: $0.sourceStartMilliseconds,
                                                              durationMilliseconds: $0.durationMilliseconds) }
            guard let last = ranges.last else { continue }
            let work = try await updateMedia(taskID: taskID, mediaID: mediaID) {
                try $0.planExtractedAudio(parameters: parameters, ranges: ranges,
                                          through: last.sourceStartMilliseconds + last.durationMilliseconds)
            }
            guard work.count == audio.count else { throw CheckpointError.invalidRecord }
            // Overlap external inference with translation, but never have two checkpoint writers.
            var prefetched: [UUID: Result<TranscriptionEvidence, Error>] = [:]
            if let settings = parameters.translation, translationFailure == nil, planned.isEmpty,
               let current = library.task(for: taskID)?.items.first(where: { $0.id == mediaID }),
               current.cues.count >= settings.batchSize, current.cues.count - settings.batchSize >= 2,
               let record = current.checkpoint, record.chunks.first?.isSettled == true {
                let plan = try current.recoveryPlan(media: media, parameters: parameters, ranges: record.chunks.map(\.range))
                // Pending snapshots from an interrupted run are revalidated by the final recovery pass.
                let count = plan.untranslatedCueIDs.count / settings.batchSize * settings.batchSize
                if count > 0 {
                    let batches: [[UUID]]
                    do {
                        batches = try SubtitleTranslationBatchPlanner.batches(cues: current.cues,
                            pendingIDs: Array(plan.untranslatedCueIDs.prefix(count)), targetLanguage: settings.targetLanguage,
                            batchSize: settings.batchSize)
                    } catch {
                        try await updateMedia(taskID: taskID, mediaID: mediaID) { $0.status = .failed(reason: error.localizedDescription) }
                        return
                    }
                    let ids = try await updateMedia(taskID: taskID, mediaID: mediaID) {
                        try $0.prepareTranslationBatches(cueIDBatches: batches)
                    }
                    let window = Self.inferenceWindow(work, audio: audio, from: 0, settings: parameters.transcription)
                    async let next = Self.requestWindow(window) { [pipeline] input in
                        try await pipeline.transcribe(mediaID: mediaID, audio: input, settings: parameters.transcription, retrying: false) { _ in }
                    }
                    try await translateBatches(taskID: taskID, mediaID: mediaID, settings: settings, batchIDs: ids)
                    progressText = String(localized: "正在转写", bundle: voxlineLocalizationBundle)
                    prefetched = await next
                    if let status = library.task(for: taskID)?.items.first(where: { $0.id == mediaID })?.status {
                        switch status {
                        case .failed, .translationPaused: translationFailure = status
                        case .cancelled: return
                        default: break
                        }
                    }
                }
            }
            guard try await recognize(taskID: taskID, mediaID: mediaID, media: media, parameters: parameters,
                                      work: work, audio: audio, prefetched: prefetched) else { return }
            guard let record = library.task(for: taskID)?.items.first(where: { $0.id == mediaID })?.checkpoint else {
                throw CheckpointError.missingCheckpoint
            }
            let ids = Set(work.map(\.id))
            planned += record.chunks.filter { ids.contains($0.id) && !$0.isSettled }.map(\.range)
        }
        await producer
        try await updateMedia(taskID: taskID, mediaID: mediaID) {
            if target != nil { try $0.settleProcessingStatus() }
            else { try $0.finishExtraction(ranges: planned) }
            if let translationFailure, planned.isEmpty { $0.status = translationFailure }
        }
        if let translation = parameters.translation, translationFailure == nil {
            try await translateMedia(taskID: taskID, mediaID: mediaID, settings: translation)
        }
    }

    /// A window owns only external calls. The queue remains the sole writer of durable state.
    nonisolated private static func requestWindow<Input: Sendable, Output: Sendable>(
        _ inputs: [(UUID, Input)], request: @escaping @Sendable (Input) async throws -> Output
    ) async -> [UUID: Result<Output, Error>] {
        await withTaskGroup(of: (UUID, Result<Output, Error>).self) { group in
            for (id, input) in inputs {
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        return (id, .success(try await request(input)))
                    } catch { return (id, .failure(error)) }
                }
            }
            var responses: [UUID: Result<Output, Error>] = [:]
            for await (id, response) in group { responses[id] = response }
            return responses
        }
    }

    private static func inferenceWindow(_ work: [TranscriptionChunkCheckpoint], audio: [TranscriptionAudio],
                                        from position: Int, settings: TranscriptionSettings) -> [(UUID, TranscriptionAudio)] {
        let width = settings.scheduling.requests
        return work.indices.dropFirst(position).prefix(width).prefix { index in
            switch work[index].state {
            case .failed(_, .some), .cancelled(.some): return false
            default: return true
            }
        }.map { (work[$0].id, audio[$0]) }
    }

    private func recognize(taskID: UUID, mediaID: UUID, media: MediaIdentity, parameters: TaskParameters,
                           work: [TranscriptionChunkCheckpoint], audio: [TranscriptionAudio],
                           prefetched: [UUID: Result<TranscriptionEvidence, Error>]) async throws -> Bool {
        var responses = prefetched
        guard let chunks = library.task(for: taskID)?.items.first(where: { $0.id == mediaID })?.checkpoint?.chunks else {
            throw CheckpointError.missingCheckpoint
        }
        let positions = Dictionary(uniqueKeysWithValues: chunks.enumerated().map { ($0.element.id, $0.offset) })
        var throttled = false
        for (position, chunk) in work.enumerated() {
            if throttled && responses.isEmpty { return false }
            let input = audio[position]
            let chunkID = chunk.id
            if Task.isCancelled {
                try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) { $0.status = .cancelled }
                return false
            }
            guard let index = positions[chunkID], chunk.range.sourceStartMilliseconds == input.sourceStartMilliseconds,
                  chunk.range.durationMilliseconds == input.durationMilliseconds else { throw CheckpointError.unknownWork }
            let savedRecognition: TranscriptionEvidence?
            switch chunks[index].state {
            case .failed(_, let evidence), .cancelled(let evidence):
                if let evidence, evidence.settings == parameters.transcription {
                    savedRecognition = evidence
                } else { savedRecognition = nil }
            default: savedRecognition = nil
            }
            let sourceID = try await updateMedia(taskID: taskID, mediaID: mediaID) { try $0.beginTranscriptionChunk(chunkID, at: index) }
            let decodingID = UUID()
            progressID = decodingID
            let percent = Int(Double(input.sourceStartMilliseconds) / Double(media.durationMilliseconds) * 100)
            progressText = String(localized: "正在转写 \(percent)%", bundle: voxlineLocalizationBundle)
            let evidence: TranscriptionEvidence
            do {
                if chunkID != forcedChunkID, let savedRecognition, let recovered = try pipeline.recoverRecognition(savedRecognition) {
                    evidence = recovered
                } else {
                    let report: @Sendable (TranscriptionProgress) -> Void = { progress in
                        Task { @MainActor in
                            guard self.progressID == decodingID else { return }
                            let detail: String
                            switch progress {
                            case .uploadingAudio(let sent, let total):
                                detail = String(localized: "正在上传音频", bundle: voxlineLocalizationBundle)
                                if total > 0 {
                                    self.progressText = String(localized: "正在上传音频 \(Int(Double(sent) / Double(total) * 100))%", bundle: voxlineLocalizationBundle)
                                    return
                                }
                            case .awaitingTranscription: detail = String(localized: "等待转写服务", bundle: voxlineLocalizationBundle)
                            case .retryingAudio(let attempt, let delay): detail = String(localized: "转写重试 \(attempt)／3，等待 \(Int(delay.rounded(.up))) 秒", bundle: voxlineLocalizationBundle)
                            case .readingAudio: detail = String(localized: "读取音频", bundle: voxlineLocalizationBundle)
                            case .loadingModel: detail = String(localized: "正在准备转写", bundle: voxlineLocalizationBundle)
                            case .detectingLanguage: detail = String(localized: "识别语言", bundle: voxlineLocalizationBundle)
                            case .decoding: detail = String(localized: "正在转写", bundle: voxlineLocalizationBundle)
                            case .completed: detail = String(localized: "正在保存字幕", bundle: voxlineLocalizationBundle)
                            }
                            let text = String(localized: "\(detail) · \(percent)%", bundle: voxlineLocalizationBundle)
                            if self.progressText != text { self.progressText = text }
                        }
                    }
                    if responses.isEmpty, parameters.transcription.scheduling.requests > 1 {
                        let window = Self.inferenceWindow(work, audio: audio, from: position, settings: parameters.transcription)
                        if window.count > 1 {
                            responses = await Self.requestWindow(window) { [pipeline] input in
                                try await pipeline.transcribe(mediaID: mediaID, audio: input, settings: parameters.transcription, retrying: false, progress: report)
                            }
                        }
                    }
                    if let response = responses.removeValue(forKey: chunkID) {
                        evidence = try response.get()
                    } else {
                        evidence = try await pipeline.transcribe(mediaID: mediaID, audio: input, settings: parameters.transcription,
                            retrying: savedRecognition != nil || chunkID == forcedChunkID, progress: report)
                    }
                }
            } catch {
                progressID = nil
                let failure = error as? TranscriptionFailure
                if Task.isCancelled || error is CancellationError || failure?.isCancelled == true {
                    var cancelledEvidence = failure?.evidence
                    cancelledEvidence?.outcome = .cancelled
                    try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) {
                        try $0.recordTranscriptionCancellation(chunkID, sourceID: sourceID, evidence: cancelledEvidence)
                    }
                    return false
                }
                try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) {
                    try $0.recordTranscriptionFailure(chunkID, sourceID: sourceID, reason: error.localizedDescription, evidence: failure?.evidence ?? savedRecognition)
                }
                if let failure, case .http(let status, _) = failure.cause as? CloudTranscriptionError,
                   [429, 503].contains(status) { throttled = true }
                continue
            }
            progressID = nil
            if Task.isCancelled {
                var cancelledEvidence = evidence
                cancelledEvidence.outcome = .cancelled
                cancelledEvidence.failureReason = String(localized: "处理已取消，保留未提交的转写证据。", bundle: voxlineLocalizationBundle)
                try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) {
                    try $0.recordTranscriptionCancellation(chunkID, sourceID: sourceID, evidence: cancelledEvidence)
                }
                return false
            }
            let result: SubtitleSegmentationResult
            do { result = try SubtitleSegmenter.segment(evidence, sourceID: sourceID, mediaDurationMilliseconds: media.durationMilliseconds) }
            catch {
                try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) {
                    try $0.recordTranscriptionFailure(chunkID, sourceID: sourceID, reason: error.localizedDescription, evidence: evidence, at: index)
                }
                continue
            }
            // Saving is outside the Provider catch: I/O failure must stop the queue rather than be
            // mistaken for a failed inference and allow later work to overwrite unsaved results.
            do {
                try await updateMedia(taskID: taskID, mediaID: mediaID) { try $0.commitTranscriptionChunk(chunkID, result: result, at: index) }
            } catch let error as DomainValidationError {
                // A newly submitted range can conflict with manual timing. Keep the edit and the
                // raw inference, fail this range, and let the other media continue.
                try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) {
                    try $0.recordTranscriptionFailure(chunkID, sourceID: sourceID, reason: error.localizedDescription, evidence: evidence, at: index)
                }
            }
        }
        return !throttled
    }

    private func translateMedia(taskID: UUID, mediaID: UUID, settings: TranslationSettings) async throws {
        guard let item = library.task(for: taskID)?.items.first(where: { $0.id == mediaID }),
              let checkpoint = item.checkpoint else { throw CheckpointError.missingCheckpoint }
        guard checkpoint.transcriptionSettled else { return }
        if Task.isCancelled {
            try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) { $0.status = .cancelled }
            return
        }
        let plan = try item.recoveryPlan(media: checkpoint.media, parameters: checkpoint.parameters, ranges: checkpoint.chunks.map(\.range))
        let newBatches: [[UUID]]
        do {
            newBatches = try SubtitleTranslationBatchPlanner.batches(cues: item.cues, pendingIDs: plan.untranslatedCueIDs,
                targetLanguage: settings.targetLanguage, batchSize: settings.batchSize)
        } catch {
            try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) { $0.status = .failed(reason: error.localizedDescription) }
            return
        }
        let batchIDs = try await updateMedia(taskID: taskID, mediaID: mediaID) { item in
            try plan.translationBatchIDs + item.prepareTranslationBatches(cueIDBatches: newBatches)
        }
        if batchIDs.isEmpty {
            try await updateMedia(taskID: taskID, mediaID: mediaID) {
                try $0.settleProcessingStatus()
            }
            return
        }
        try await translateBatches(taskID: taskID, mediaID: mediaID, settings: settings, batchIDs: batchIDs)
    }

    private func translateBatches(taskID: UUID, mediaID: UUID, settings: TranslationSettings, batchIDs: [UUID]) async throws {
        defer { translationRetryWait = nil }
        guard let initial = library.task(for: taskID)?.items.first(where: { $0.id == mediaID }) else { throw CheckpointError.taskUnavailable }
        var workIndex = try TranslationCheckpointIndex(item: initial)
        var pendingBatchIDs = batchIDs
        var splitChildren = Set<UUID>()
        var sent: [UUID: (request: SubtitleTranslationRequest, response: Result<[TranslationBatchOutput], Error>)] = [:]
        var batchPosition = 0
        batchLoop: while batchPosition < pendingBatchIDs.count {
            if Task.isCancelled {
                try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) { $0.status = .cancelled }
                return
            }
            if sent.isEmpty, settings.api != nil, translationPipeline.supportsConcurrentRequests,
               batchPosition + 1 < pendingBatchIDs.count,
               let snapshot = library.task(for: taskID)?.items.first(where: { $0.id == mediaID }),
               let batches = snapshot.checkpoint?.translationBatches {
                let pair = pendingBatchIDs[batchPosition...].prefix(2)
                var requests: [(UUID, SubtitleTranslationRequest)] = []
                for id in pair {
                    guard let position = workIndex.batchPosition(id, in: batches),
                          batches[position].inputs.allSatisfy({ input in
                              workIndex.cuePosition(input.cueID, in: snapshot.cues).map { input.matches(snapshot.cues[$0]) } == true
                          }) else { break }
                    requests.append((id, try SubtitleTranslationRequest(inputs: batches[position].inputs, cues: snapshot.cues,
                        cuePosition: { workIndex.cuePosition($0, in: snapshot.cues) })))
                }
                if requests.count == 2 {
                    progressText = String(localized: "正在翻译 \(snapshot.cues.filter(\.hasTranslation).count * 100 / max(1, snapshot.cues.count))%", bundle: voxlineLocalizationBundle)
                    let responses = await Self.requestWindow(requests) { [translationPipeline] request in
                        try await translationPipeline.translate(settings: settings, request: request)
                    }
                    for (id, request) in requests {
                        guard let response = responses[id] else { throw CheckpointError.unknownWork }
                        sent[id] = (request, response)
                    }
                    // Persist a successful sibling before entering backoff or splitting a failed request.
                    if case .failure = responses[pendingBatchIDs[batchPosition]],
                       case .success = responses[pendingBatchIDs[batchPosition + 1]] {
                        pendingBatchIDs.swapAt(batchPosition, batchPosition + 1)
                    }
                }
            }
            let batchID = pendingBatchIDs[batchPosition]
            let dispatched = sent.removeValue(forKey: batchID)
            let request: SubtitleTranslationRequest
            do {
                request = try await updateMedia(taskID: taskID, mediaID: mediaID) { item in
                    let batch = try item.beginTranslationBatch(batchID, using: workIndex)
                    if let dispatched {
                        guard dispatched.request.inputs == batch.inputs else { throw CheckpointError.editedCue }
                        return dispatched.request
                    }
                    return try SubtitleTranslationRequest(inputs: batch.inputs, cues: item.cues,
                        cuePosition: { workIndex.cuePosition($0, in: item.cues) })
                }
            } catch let error as CheckpointError {
                try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) { $0.status = .failed(reason: error.localizedDescription) }
                return
            }
            guard let current = library.task(for: taskID)?.items.first(where: { $0.id == mediaID }) else { throw CheckpointError.taskUnavailable }
            progressText = String(localized: "正在翻译 \(current.cues.isEmpty ? 100 : current.cues.filter(\.hasTranslation).count * 100 / current.cues.count)%", bundle: voxlineLocalizationBundle)
            var outputs: [TranslationBatchOutput]?
            var retries = 0
            var responseRetries = 0
            while outputs == nil {
                do {
                    try Task.checkCancellation()
                    if retries > 0 || responseRetries > 0 {
                        guard let latest = library.task(for: taskID)?.items.first(where: { $0.id == mediaID }),
                              request.inputs.allSatisfy({ input in
                                  workIndex.cuePosition(input.cueID, in: latest.cues).map { input.matches(latest.cues[$0]) } == true
                              }) else {
                            throw CheckpointError.editedCue
                        }
                    }
                    if let dispatched, retries == 0, responseRetries == 0 {
                        outputs = try dispatched.response.get()
                    } else {
                        outputs = try await translationPipeline.translate(settings: settings, request: request)
                    }
                    try Task.checkCancellation()
                } catch {
                    if Task.isCancelled || error is CancellationError {
                        try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) { try $0.recordTranslationCancellation(batchID) }
                        return
                    }
                    if (error as? SubtitleTranslationError)?.isRecoverableResponse == true {
                        if responseRetries == 0 {
                            responseRetries += 1
                            continue
                        }
                        // Each original batch may split once; each child gets one response retry.
                        // This bounds model calls while keeping successful children durable.
                        if request.inputs.count > 1, !splitChildren.contains(batchID) {
                            let childIDs: [UUID]
                            do {
                                childIDs = try await updateMedia(taskID: taskID, mediaID: mediaID) {
                                    try $0.splitTranslationBatch(batchID, using: workIndex)
                                }
                            } catch let error as CheckpointError {
                                try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) {
                                    try $0.recordTranslationFailure(batchID, reason: error.localizedDescription)
                                }
                                return
                            }
                            guard let latest = library.task(for: taskID)?.items.first(where: { $0.id == mediaID }) else {
                                throw CheckpointError.taskUnavailable
                            }
                            workIndex = try TranslationCheckpointIndex(item: latest)
                            pendingBatchIDs.replaceSubrange(batchPosition...batchPosition, with: childIDs)
                            splitChildren.formUnion(childIDs)
                            continue batchLoop
                        }
                    }
                    let delay = (error as? SubtitleTranslationError)?.retryDelay(attempt: retries + 1, jitter: retryJitter())
                    guard let delay, retries < 3 else {
                        try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) {
                            try $0.recordTranslationFailure(batchID, reason: error.localizedDescription, pauseForRetry: delay != nil)
                        }
                        return
                    }
                    retries += 1
                    translationRetryWait = TranslationRetryWait(deadline: .now.addingTimeInterval(delay),
                        attempt: retries, reason: error.localizedDescription)
                    do {
                        try await retrySleep(.seconds(delay))
                        try Task.checkCancellation()
                    } catch {
                        if Task.isCancelled || error is CancellationError {
                            try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) { try $0.recordTranslationCancellation(batchID) }
                        } else {
                            try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) { try $0.recordTranslationFailure(batchID, reason: error.localizedDescription) }
                        }
                        return
                    }
                    translationRetryWait = nil
                }
            }
            guard let outputs else { throw CheckpointError.staleResult }
            do {
                try await updateMedia(taskID: taskID, mediaID: mediaID) { try $0.commitTranslationBatch(batchID, outputs: outputs, using: workIndex) }
            } catch let error as CheckpointError {
                try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) { try $0.recordTranslationFailure(batchID, reason: error.localizedDescription) }
                return
            }
            batchPosition += 1
        }
    }

    @discardableResult
    private func updateMedia<Result>(taskID: UUID, mediaID: UUID, publishingImmediately: Bool = false, mutation: (inout TaskMediaItem) throws -> Result) async throws -> Result {
        try await library.commitWorkerCheckpoint(taskID: taskID, publishingImmediately: publishingImmediately) { task in
            guard let index = task.items.firstIndex(where: { $0.id == mediaID }) else { throw CheckpointError.unknownWork }
            return try mutation(&task.items[index])
        }
    }

    @discardableResult
    private func updateMedia<Result>(taskID: UUID, mediaID: UUID, publishingImmediately: Bool = false, mutation: (inout TaskMediaItem) throws -> Result) throws -> Result {
        try library.commitCheckpoint(taskID: taskID, publishingImmediately: publishingImmediately) { task in
            guard let index = task.items.firstIndex(where: { $0.id == mediaID }) else { throw CheckpointError.unknownWork }
            return try mutation(&task.items[index])
        }
    }
}

public struct TranslationRetryWait {
    public let deadline: Date
    public let attempt: Int
    public let reason: String

    public func label(at date: Date) -> String {
        let seconds = max(0, ceil(deadline.timeIntervalSince(date)))
        return String(localized: "\(reason) \(seconds.formatted(.number.precision(.fractionLength(0)))) 秒后自动重试（\(attempt)／3）", bundle: voxlineLocalizationBundle)
    }
}

public enum QueueError: Error, LocalizedError, Equatable {
    case busy, noWork, unavailable(String)
    public var errorDescription: String? {
        switch self {
        case .busy: String(localized: "已有任务处理中，请等待处理或取消结束后再开始。", bundle: voxlineLocalizationBundle)
        case .noWork: String(localized: "没有可处理的媒体；已完成成果与已有校对字幕不会重跑。", bundle: voxlineLocalizationBundle)
        case .unavailable(let reason): reason
        }
    }
}
