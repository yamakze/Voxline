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
    private var transcriptionBlocked = false
    private var translationBlocked = false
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
        transcriptionBlocked = false
        translationBlocked = false
        worker = Task {
            await CloudRequestScope.$current.withValue(CloudRequestScope()) {
                await self.consume(taskID: taskID, parameters: parameters, mediaIDs: mediaIDs, translationBatchIDs: translationBatchIDs)
            }
        }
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
        // A run uses one frozen transcription service. Imported subtitles can still be translated.
        if transcriptionBlocked { return }
        try await updateMedia(taskID: taskID, mediaID: mediaID) { $0.status = .running(stage: .audioExtraction) }
        let extractionID = UUID()
        progressID = extractionID
        progressText = String(localized: "正在检查与提取音频", bundle: voxlineLocalizationBundle)
        extractionFraction = nil
        // The producer may prepare one more PCM block while the current block is recognized.
        let (stream, output) = AudioBatchStream.makeStream()
        let target = forcedChunkID.flatMap { id in item.checkpoint?.chunks.first { $0.id == id } }
        async let _: Void = pipeline.produceAudio(item: item, settings: parameters.transcription, target: target?.range, output: output) { progress in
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
        defer { extractionFraction = nil; progressID = nil }
        try await withThrowingTaskGroup(of: PipelineReply.self) { group in
            try await consumeAudio(stream, taskID: taskID, mediaID: mediaID, media: media, parameters: parameters,
                                   target: target, extractionID: extractionID, group: &group)
        }
    }

    private enum PipelineReply: Sendable {
        case speech(UUID, Result<TranscriptionEvidence, Error>)
        case translation(TranslationSettings, TranslationReply)
    }

    private func consumeAudio(_ stream: AudioBatchStream, taskID: UUID, mediaID: UUID, media: MediaIdentity,
                              parameters: TaskParameters, target: TranscriptionChunkCheckpoint?, extractionID: UUID,
                              group: inout ThrowingTaskGroup<PipelineReply, Error>) async throws {
        async let warmup: Void = pipeline.prewarm(parameters.transcription)
        var iterator = stream.makeAsyncIterator()
        var failedRanges: [TranscriptionChunkRange] = []
        var firstBlock = true
        var translationFailure: TaskMediaStatus?
        var width: Int {
            guard let cloud = parameters.transcription.cloud else { return 1 }
            let ceiling = cloud.protocolKind.usesSpeechChunks ? 4 : 2
            return CloudRequestScope.current?.uploadLimit(for: cloud.serviceID, maximum: ceiling) ?? ceiling
        }
        var pending: [(TranscriptionChunkCheckpoint, TranscriptionAudio)] = []
        var replies: [UUID: Result<TranscriptionEvidence, Error>] = [:]
        var inFlight = 0

        let cloud = parameters.transcription.cloud != nil
        let parallelTranslation = cloud && parameters.translation?.api != nil && translationPipeline.supportsConcurrentRequests
        var translating = 0
        var nextCueCount = 0

        // Only this consumer writes checkpoints. Recognition commits in timeline order,
        // while translations of stable prefixes can finish in either order.
        func drain(_ group: inout ThrowingTaskGroup<PipelineReply, Error>, all: Bool) async throws -> Bool {
            while (inFlight + translating > 0) && (all || transcriptionBlocked || inFlight >= width || pending.count >= width * 2) {
                guard let event = try await group.next() else { throw CheckpointError.unknownWork }
                switch event {
                case .translation(let settings, let reply):
                    translating -= 1
                    try await translateBatches(taskID: taskID, mediaID: mediaID, settings: settings,
                                               batchIDs: [reply.id], received: reply)
                    if let status = library.task(for: taskID)?.items.first(where: { $0.id == mediaID })?.status {
                        switch status {
                        case .failed, .translationPaused: translationFailure = status
                        case .cancelled: return false
                        default: break
                        }
                    }
                case .speech(let id, let reply):
                    inFlight -= 1
                    replies[id] = reply
                    if case .failure(let error) = reply, Self.blocksTranscription(error) { transcriptionBlocked = true }
                    while let (chunk, input) = pending.first, let result = replies.removeValue(forKey: chunk.id) {
                        pending.removeFirst()
                        guard try await recognize(taskID: taskID, mediaID: mediaID, media: media, settings: parameters.transcription,
                            chunk: chunk, input: input, response: result, failedRanges: &failedRanges) else { return false }
                        progressID = pending.first?.0.id
                    }
                }
                guard parallelTranslation, inFlight + translating > 0, translating < 2, !transcriptionBlocked, !translationBlocked,
                      !Task.isCancelled, translationFailure == nil, failedRanges.isEmpty, let settings = parameters.translation,
                      let item = library.task(for: taskID)?.items.first(where: { $0.id == mediaID }),
                      item.cues.count >= nextCueCount, item.cues.count - 2 >= settings.batchSize else { continue }
                let batches: [[UUID]]
                do { batches = try translationBatches(for: item, settings: settings, limit: 2 - translating).new }
                catch {
                    translationFailure = .failed(reason: error.localizedDescription)
                    continue
                }
                nextCueCount = batches.count < 2 - translating ? item.cues.count + 1 : 0
                guard !batches.isEmpty else { continue }
                let requests = try await updateMedia(taskID: taskID, mediaID: mediaID) { item in
                    let ids = try item.prepareTranslationBatches(cueIDBatches: batches)
                    let index = try TranslationCheckpointIndex(item: item)
                    return try ids.map { id -> (UUID, SubtitleTranslationRequest) in
                        guard let records = item.checkpoint?.translationBatches,
                              let i = index.batchPosition(id, in: records) else { throw CheckpointError.unknownWork }
                        return (id, try SubtitleTranslationRequest(inputs: records[i].inputs, cues: item.cues,
                            cuePosition: { index.cuePosition($0, in: item.cues) }))
                    }
                }
                for (id, request) in requests {
                    translating += 1
                    group.addTask { [translationPipeline] in
                        .translation(settings, await Self.translationReply(translationPipeline, id, settings, request))
                    }
                }
            }
            return !transcriptionBlocked
        }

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
                audio = batch
                firstBlock = false
            } catch {
                guard try await drain(&group, all: true) else { return }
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
                guard try await recognize(taskID: taskID, mediaID: mediaID, media: media, settings: parameters.transcription,
                                          chunk: target, input: audio[0], response: nil, failedRanges: &failedRanges) else { return }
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
            if cloud {
                for (chunk, input) in zip(work, audio) {
                    guard try await drain(&group, all: false) else { return }
                    switch chunk.state {
                    case .failed(_, .some), .cancelled(.some):
                        // Recovery must consult saved recognition before starting a paid request.
                        guard try await drain(&group, all: true),
                              try await recognize(taskID: taskID, mediaID: mediaID, media: media, settings: parameters.transcription,
                                  chunk: chunk, input: input, response: nil, failedRanges: &failedRanges),
                              !transcriptionBlocked else { return }
                    default:
                        if pending.isEmpty { progressID = chunk.id }
                        let report = progressReporter(chunk.id, input: input, media: media)
                        pending.append((chunk, input))
                        inFlight += 1
                        group.addTask { [pipeline] in
                            do {
                                try Task.checkCancellation()
                                let evidence = try await pipeline.transcribe(mediaID: mediaID, audio: input,
                                    settings: parameters.transcription, retrying: false, progress: report)
                                return .speech(chunk.id, .success(evidence))
                            } catch { return .speech(chunk.id, .failure(error)) }
                        }
                    }
                }
            }
            if parallelTranslation { continue }
            // Overlap external inference with translation, but never have two checkpoint writers.
            var prefetched: Result<TranscriptionEvidence, Error>?
            if let settings = parameters.translation, translationFailure == nil, !translationBlocked, failedRanges.isEmpty,
               let current = library.task(for: taskID)?.items.first(where: { $0.id == mediaID }),
               current.cues.count >= settings.batchSize, current.cues.count - settings.batchSize >= 2,
               let record = current.checkpoint, record.chunks.first?.isSettled == true {
                let batches: [[UUID]]
                do { batches = try translationBatches(for: current, settings: settings).new }
                catch {
                    try await updateMedia(taskID: taskID, mediaID: mediaID) { $0.status = .failed(reason: error.localizedDescription) }
                    return
                }
                if !batches.isEmpty {
                    let ids = try await updateMedia(taskID: taskID, mediaID: mediaID) {
                        try $0.prepareTranslationBatches(cueIDBatches: batches)
                    }
                    async let next = prefetchLocal(work.first, input: audio[0], mediaID: mediaID, settings: parameters.transcription)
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
            if cloud { continue }
            for (position, chunk) in work.enumerated() {
                guard try await recognize(taskID: taskID, mediaID: mediaID, media: media, settings: parameters.transcription,
                    chunk: chunk, input: audio[position], response: position == 0 ? prefetched : nil,
                    failedRanges: &failedRanges) else { return }
            }
        }
        guard try await drain(&group, all: true) else { return }
        try await updateMedia(taskID: taskID, mediaID: mediaID) {
            if target != nil { try $0.settleProcessingStatus() }
            else { try $0.finishExtraction(ranges: failedRanges) }
            if let translationFailure, failedRanges.isEmpty { $0.status = translationFailure }
        }
        if let translation = parameters.translation, translationFailure == nil {
            try await translateMedia(taskID: taskID, mediaID: mediaID, settings: translation)
        }
    }

    private func prefetchLocal(_ chunk: TranscriptionChunkCheckpoint?, input: TranscriptionAudio,
                               mediaID: UUID, settings: TranscriptionSettings) async -> Result<TranscriptionEvidence, Error>? {
        guard settings.cloud == nil, let chunk else { return nil }
        switch chunk.state {
        case .failed(_, .some), .cancelled(.some): return nil
        default: break
        }
        do {
            try Task.checkCancellation()
            let result = try await pipeline.transcribe(mediaID: mediaID, audio: input, settings: settings, retrying: false) { _ in }
            return .success(result)
        } catch { return .failure(error) }
    }

    private static func blocksTranscription(_ error: any Error) -> Bool {
        let cause = (error as? TranscriptionFailure)?.cause ?? error
        if cause is TranslationServiceError { return true }
        switch cause as? CloudTranscriptionError {
        case .unconfiguredService, .changedEndpoint, .invalidConfiguration: return true
        case .http(let status, _): return [401, 403, 429, 503].contains(status)
        default: return false
        }
    }

    private func progressReporter(_ decodingID: UUID, input: TranscriptionAudio, media: MediaIdentity)
        -> @Sendable (TranscriptionProgress) -> Void {
        let percent = Int(Double(input.sourceStartMilliseconds) / Double(media.durationMilliseconds) * 100)
        return { progress in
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
    }

    private func recognize(taskID: UUID, mediaID: UUID, media: MediaIdentity, settings: TranscriptionSettings,
                           chunk: TranscriptionChunkCheckpoint, input: TranscriptionAudio,
                           response: Result<TranscriptionEvidence, Error>?, failedRanges: inout [TranscriptionChunkRange]) async throws -> Bool {
        let chunkID = chunk.id
        if Task.isCancelled {
            try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) { $0.status = .cancelled }
            return false
        }
        guard let index = library.task(for: taskID)?.items.first(where: { $0.id == mediaID })?.checkpoint?.chunks
                .firstIndex(where: { $0.id == chunkID }), chunk.range.sourceStartMilliseconds == input.sourceStartMilliseconds,
              chunk.range.durationMilliseconds == input.durationMilliseconds else { throw CheckpointError.unknownWork }
        let savedRecognition: TranscriptionEvidence?
        switch chunk.state {
        case .failed(_, let evidence), .cancelled(let evidence):
            if let evidence, evidence.settings == settings {
                savedRecognition = evidence
            } else { savedRecognition = nil }
        default: savedRecognition = nil
        }
        // A prefetched reply has no pending inference. Begin it inside its result checkpoint.
        let runningID: UUID?
        if response == nil {
            runningID = try await updateMedia(taskID: taskID, mediaID: mediaID) { try $0.beginTranscriptionChunk(chunkID, at: index) }
        } else { runningID = nil }
        func sourceID(in item: inout TaskMediaItem) throws -> UUID {
            try runningID ?? item.beginTranscriptionChunk(chunkID, at: index)
        }
        let decodingID = UUID()
        progressID = decodingID
        let percent = Int(Double(input.sourceStartMilliseconds) / Double(media.durationMilliseconds) * 100)
        progressText = String(localized: "正在转写 \(percent)%", bundle: voxlineLocalizationBundle)
        let evidence: TranscriptionEvidence
        do {
            if chunkID != forcedChunkID, let savedRecognition, let recovered = try pipeline.recoverRecognition(savedRecognition) {
                evidence = recovered
            } else if let response {
                evidence = try response.get()
            } else {
                evidence = try await pipeline.transcribe(mediaID: mediaID, audio: input, settings: settings,
                    retrying: savedRecognition != nil || chunkID == forcedChunkID,
                    progress: progressReporter(decodingID, input: input, media: media))
            }
        } catch {
            progressID = nil
            let failure = error as? TranscriptionFailure
            if Task.isCancelled || error is CancellationError || failure?.isCancelled == true {
                var cancelledEvidence = failure?.evidence
                cancelledEvidence?.outcome = .cancelled
                try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) {
                    let id = try sourceID(in: &$0)
                    try $0.recordTranscriptionCancellation(chunkID, sourceID: id, evidence: cancelledEvidence)
                }
                return false
            }
            try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) {
                let id = try sourceID(in: &$0)
                try $0.recordTranscriptionFailure(chunkID, sourceID: id, reason: error.localizedDescription, evidence: failure?.evidence ?? savedRecognition)
            }
            if settings.cloud != nil && Self.blocksTranscription(error) {
                transcriptionBlocked = true
                taskFailure = TaskFailure(taskID: taskID, message: error.localizedDescription)
            }
            failedRanges.append(chunk.range)
            return true
        }
        progressID = nil
        if Task.isCancelled {
            var cancelledEvidence = evidence
            cancelledEvidence.outcome = .cancelled
            cancelledEvidence.failureReason = String(localized: "处理已取消，保留未提交的转写证据。", bundle: voxlineLocalizationBundle)
            try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) {
                let id = try sourceID(in: &$0)
                try $0.recordTranscriptionCancellation(chunkID, sourceID: id, evidence: cancelledEvidence)
            }
            return false
        }
        // Only segmentation and invalid manual timing are recoverable here. Storage errors
        // must escape the queue so a later checkpoint cannot overwrite an unsaved result.
        do {
            let committed = try await updateMedia(taskID: taskID, mediaID: mediaID) { item in
                let id = try sourceID(in: &item)
                let result: SubtitleSegmentationResult
                do { result = try SubtitleSegmenter.segment(evidence, sourceID: id, mediaDurationMilliseconds: media.durationMilliseconds) }
                catch {
                    try item.recordTranscriptionFailure(chunkID, sourceID: id, reason: error.localizedDescription, evidence: evidence, at: index)
                    return false
                }
                try item.commitTranscriptionChunk(chunkID, result: result, at: index)
                return true
            }
            if !committed { failedRanges.append(chunk.range) }
        } catch let error as DomainValidationError {
            try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) { item in
                let id = try sourceID(in: &item)
                try item.recordTranscriptionFailure(chunkID, sourceID: id, reason: error.localizedDescription, evidence: evidence, at: index)
            }
            failedRanges.append(chunk.range)
        }
        return true
    }

    private func translateMedia(taskID: UUID, mediaID: UUID, settings: TranslationSettings) async throws {
        guard let item = library.task(for: taskID)?.items.first(where: { $0.id == mediaID }),
              let checkpoint = item.checkpoint else { throw CheckpointError.missingCheckpoint }
        guard checkpoint.transcriptionSettled else { return }
        if Task.isCancelled {
            try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) { $0.status = .cancelled }
            return
        }
        if translationBlocked {
            try await updateMedia(taskID: taskID, mediaID: mediaID) { try $0.settleProcessingStatus() }
            return
        }
        let plan: (existing: [UUID], new: [[UUID]])
        do {
            plan = try translationBatches(for: item, settings: settings)
        } catch {
            try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) { $0.status = .failed(reason: error.localizedDescription) }
            return
        }
        let batchIDs = try await updateMedia(taskID: taskID, mediaID: mediaID) { item in
            try plan.existing + item.prepareTranslationBatches(cueIDBatches: plan.new)
        }
        if batchIDs.isEmpty {
            try await updateMedia(taskID: taskID, mediaID: mediaID) {
                try $0.settleProcessingStatus()
            }
            return
        }
        try await translateBatches(taskID: taskID, mediaID: mediaID, settings: settings, batchIDs: batchIDs)
    }

    private func translationBatches(for item: TaskMediaItem, settings: TranslationSettings, limit: Int = .max) throws
        -> (existing: [UUID], new: [[UUID]]) {
        guard let record = item.checkpoint, let media = item.media else { throw CheckpointError.missingCheckpoint }
        let plan = try item.recoveryPlan(media: media, parameters: record.parameters, ranges: record.chunks.map(\.range))
        let count = plan.untranslatedCueIDs.count
        let eligible = record.transcriptionSettled ? count : count - count % settings.batchSize
        guard eligible > 0 else { return (plan.translationBatchIDs, []) }
        // The rolling window only needs enough input to fill its free slots.
        let countToPlan = eligible / settings.batchSize >= limit ? limit * settings.batchSize : eligible
        let batches = try SubtitleTranslationBatchPlanner.batches(cues: item.cues,
            pendingIDs: Array(plan.untranslatedCueIDs.prefix(countToPlan)), targetLanguage: settings.targetLanguage,
            batchSize: settings.batchSize)
        return (plan.translationBatchIDs, Array(batches.prefix(limit)))
    }

    private nonisolated static func translationReply(_ pipeline: any SubtitleTranslationPipeline, _ id: UUID,
        _ settings: TranslationSettings, _ request: SubtitleTranslationRequest) async -> TranslationReply {
        do {
            try Task.checkCancellation()
            return (id, request, .success(try await pipeline.translate(settings: settings, request: request)))
        } catch { return (id, request, .failure(error)) }
    }

    private func translateBatches(taskID: UUID, mediaID: UUID, settings: TranslationSettings,
                                  batchIDs: [UUID], received: TranslationReply? = nil) async throws {
        defer { translationRetryWait = nil }
        guard let initial = library.task(for: taskID)?.items.first(where: { $0.id == mediaID }) else { throw CheckpointError.taskUnavailable }
        let index = try TranslationCheckpointIndex(item: initial)
        try await withThrowingTaskGroup(of: TranslationReply.self) { group in
            try await translatePending(taskID: taskID, mediaID: mediaID, settings: settings, batchIDs: batchIDs,
                                       index: index, received: received, group: &group)
        }
    }

    private enum BatchAction {
        case send(SubtitleTranslationRequest), committed, failed
    }

    private typealias TranslationReply = (id: UUID, request: SubtitleTranslationRequest, response: Result<[TranslationBatchOutput], Error>)

    private func translatePending(taskID: UUID, mediaID: UUID, settings: TranslationSettings, batchIDs: [UUID],
                                  index: TranslationCheckpointIndex, received: TranslationReply?, group: inout ThrowingTaskGroup<TranslationReply, Error>) async throws {
        defer { group.cancelAll() }
        var pendingBatchIDs = batchIDs
        var workIndex = index
        var splitChildren = Set<UUID>()
        var sent: [UUID: TranslationReply] = [:]
        if let received { sent[received.id] = received }
        var batchPosition = 0
        var inFlight = 0
        batchLoop: while batchPosition < pendingBatchIDs.count {
            if Task.isCancelled {
                try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) { $0.status = .cancelled }
                return
            }
            if received == nil, sent.isEmpty, settings.api != nil, translationPipeline.supportsConcurrentRequests,
               inFlight > 0 || batchPosition + 1 < pendingBatchIDs.count,
               let snapshot = library.task(for: taskID)?.items.first(where: { $0.id == mediaID }),
               let batches = snapshot.checkpoint?.translationBatches {
                // Completed translations can commit independently. Refill the free slot immediately.
                while inFlight < 2, batchPosition + inFlight < pendingBatchIDs.count {
                    let id = pendingBatchIDs[batchPosition + inFlight]
                    guard let position = workIndex.batchPosition(id, in: batches),
                          batches[position].inputs.allSatisfy({ input in
                              workIndex.cuePosition(input.cueID, in: snapshot.cues).map { input.matches(snapshot.cues[$0]) } == true
                          }) else { break }
                    let request = try SubtitleTranslationRequest(inputs: batches[position].inputs, cues: snapshot.cues,
                        cuePosition: { workIndex.cuePosition($0, in: snapshot.cues) })
                    group.addTask { [translationPipeline] in
                        await Self.translationReply(translationPipeline, id, settings, request)
                    }
                    inFlight += 1
                }
                if inFlight > 0 {
                    progressText = String(localized: "正在翻译 \(snapshot.cues.filter(\.hasTranslation).count * 100 / max(1, snapshot.cues.count))%", bundle: voxlineLocalizationBundle)
                    // Drain siblings on error so no result is lost while splitting or retrying.
                    repeat {
                        guard let reply = try await group.next() else { throw CheckpointError.unknownWork }
                        inFlight -= 1
                        sent[reply.id] = reply
                        if case .success = reply.response {
                            if reply.id != pendingBatchIDs[batchPosition] {
                                pendingBatchIDs.swapAt(batchPosition, batchPosition + 1)
                            }
                            break
                        }
                    } while inFlight > 0
                }
            }
            let batchID = pendingBatchIDs[batchPosition]
            let dispatched = sent.removeValue(forKey: batchID)
            let request: SubtitleTranslationRequest
            do {
                if Task.isCancelled {
                    try await updateMedia(taskID: taskID, mediaID: mediaID, publishingImmediately: true) { $0.status = .cancelled }
                    return
                }
                let action: BatchAction = try await updateMedia(taskID: taskID, mediaID: mediaID) { item in
                    let batch = try item.beginTranslationBatch(batchID, using: workIndex)
                    guard let dispatched else {
                        return .send(try SubtitleTranslationRequest(inputs: batch.inputs, cues: item.cues,
                            cuePosition: { workIndex.cuePosition($0, in: item.cues) }))
                    }
                    guard dispatched.request.inputs == batch.inputs else { throw CheckpointError.editedCue }
                    guard case .success(let outputs) = dispatched.response else { return .send(dispatched.request) }
                    // A prefetched success can start and finish in the same durable checkpoint.
                    do { try item.commitTranslationBatch(batchID, outputs: outputs, using: workIndex) }
                    catch let error as CheckpointError {
                        try item.recordTranslationFailure(batchID, reason: error.localizedDescription)
                        return .failed
                    }
                    return .committed
                }
                switch action {
                case .send(let next): request = next
                case .failed: return
                case .committed:
                    batchPosition += 1
                    continue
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
                        if settings.api != nil {
                            switch error as? SubtitleTranslationError {
                            case .authenticationFailed, .missingCredential, .rateLimited, .temporarilyUnavailable(503, _):
                                translationBlocked = true
                            default:
                                if error is TranslationServiceError { translationBlocked = true }
                            }
                        }
                        if translationBlocked { taskFailure = TaskFailure(taskID: taskID, message: error.localizedDescription) }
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
