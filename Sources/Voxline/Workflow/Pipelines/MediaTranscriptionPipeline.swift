import Foundation
import Synchronization
import VoxlineCore
import VoxlineMedia
import VoxlineTinyASR
import VoxlineWhisperKit
import VoxlineTranslation

/// External operations of a media run. Checkpoints remain owned by the queue.
public protocol MediaTranscriptionPipeline: Sendable {
    func prewarm(_ settings: TranscriptionSettings) async
    func extractBatches(item: TaskMediaItem, progress: @escaping @Sendable (AudioExtractionProgress) -> Void,
                        yield: @escaping @Sendable ([TranscriptionAudio]) async throws -> Void) async throws
    func recoverRecognition(_ evidence: TranscriptionEvidence) throws -> TranscriptionEvidence?
    func speechChunks(from audio: [TranscriptionAudio], settings: TranscriptionSettings) async throws -> [TranscriptionAudio]
    func transcribe(mediaID: UUID, audio: TranscriptionAudio, settings: TranscriptionSettings,
                    context: TranscriptionRunContext,
                    progress: @escaping @Sendable (TranscriptionProgress) -> Void) async throws -> TranscriptionEvidence
}

private struct PreviewRangeComplete: Error {}

public extension MediaTranscriptionPipeline {
    func prewarm(_ settings: TranscriptionSettings) async {}

    /// A preview never writes recognition checkpoints or replaces edited cues.
    @concurrent
    internal func preview(item: TaskMediaItem, range: Range<Int64>, settings: TranscriptionSettings) async throws -> [SubtitleCue] {
        guard let media = item.media, !range.isEmpty, range.lowerBound >= 0,
              range.upperBound <= media.durationMilliseconds else { throw CheckpointError.invalidRange }
        let slices = Mutex<[TranscriptionAudio]>([])
        do {
            try await extractBatches(item: item, progress: { _ in }) { batch in
                for block in batch {
                    let start = max(block.sourceStartMilliseconds, range.lowerBound)
                    let limit = block.sourceStartMilliseconds + block.durationMilliseconds
                    let end = min(limit, range.upperBound)
                    if start < end, !block.isSilent {
                        let slice = try TranscriptionAudioSlicer.slice(block, range: .init(
                            sourceStartMilliseconds: start, durationMilliseconds: end - start))
                        slices.withLock { $0.append(slice) }
                    }
                    if limit >= range.upperBound { throw PreviewRangeComplete() }
                }
            }
        } catch is PreviewRangeComplete {
            // Each delivered block is already in the recoverable PCM manifest.
        }
        try Task.checkCancellation()
        let context = TranscriptionRunContext(lockedLanguage: item.checkpoint?.lockedLanguage)
        var cues: [SubtitleCue] = []
        for audio in try await speechChunks(from: slices.withLock({ $0 }), settings: settings) where !audio.isSilent {
            try Task.checkCancellation()
            let evidence = try await transcribe(mediaID: item.id, audio: audio, settings: settings, context: context, progress: { _ in })
            cues += try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: media.durationMilliseconds).cues
        }
        try Task.checkCancellation()
        guard !cues.isEmpty else { throw QueueError.unavailable(String(localized: "所选时间内未识别到语音。", bundle: voxlineLocalizationBundle)) }
        guard cues.allSatisfy({ $0.startMilliseconds >= range.lowerBound && $0.endMilliseconds <= range.upperBound })
        else { throw CheckpointError.invalidRange }
        return cues
    }

    func recoverRecognition(_ evidence: TranscriptionEvidence) throws -> TranscriptionEvidence? {
        // Apple and TinyASR supply final timestamps directly. A failed chunk has no separate
        // alignment step to replay, even when recognition finished before validation failed.
        if evidence.settings.provider == .appleSpeech || evidence.settings.provider == .tinyASR { return nil }
        if evidence.cloudResult != nil { return try CloudTranscriptionAlignment.completedEvidence(from: evidence) }
        guard WhisperKitTranscriptionProvider.hasCompleteRecognition(evidence) else { return nil }
        do { return try WhisperKitTranscriptionProvider.recoverCompletedEvidence(evidence) }
        catch WhisperTranscriptionError.invalidTiming { return nil }
    }

    func speechChunks(from audio: [TranscriptionAudio], settings: TranscriptionSettings) async throws -> [TranscriptionAudio] { audio }
}

public struct ConfiguredMediaTranscriptionPipeline: MediaTranscriptionPipeline {
    let mediaStore: LocalMediaStore
    let extractor: AudioExtractor
    let modelStore: WhisperModelStore
    let tinyStore: TinyASRModelStore
    let evidenceDirectory: URL?

    public init(mediaStore: LocalMediaStore = .shared, extractor: AudioExtractor = .shared,
         modelStore: WhisperModelStore = .shared, tinyStore: TinyASRModelStore = .shared, evidenceDirectory: URL? = nil) {
        self.mediaStore = mediaStore
        self.extractor = extractor
        self.modelStore = modelStore
        self.tinyStore = tinyStore
        self.evidenceDirectory = evidenceDirectory
    }

    public func prewarm(_ settings: TranscriptionSettings) async {
        guard settings.provider == .whisperKit else { return }
        // Speculative only. The provider retries on demand and records any failure with evidence.
        try? await modelStore.load(modelID: settings.modelID)
    }

    public func extractBatches(item: TaskMediaItem, progress: @escaping @Sendable (AudioExtractionProgress) -> Void,
                               yield: @escaping @Sendable ([TranscriptionAudio]) async throws -> Void) async throws {
        guard let media = item.media else { throw TaskValidationError.unassociatedMedia(item.id) }
        guard let bookmark = try await mediaStore.resolve(mediaID: item.id, identity: media) else {
            throw QueueError.unavailable(String(localized: "找不到本机媒体文件，请在详情中重新关联。", bundle: voxlineLocalizationBundle))
        }
        // Extraction verifies the selected track and content before reusing or producing PCM.
        _ = try await extractor.extract(mediaURL: bookmark.url, mediaID: item.id, identity: media,
                                        onChunk: { try await yield([$0]) }, onProgress: progress)
        if bookmark.isStale, !bookmark.isCloudOriginal {
            try? await mediaStore.save(mediaID: item.id, identity: media, url: bookmark.url)
        }
    }

    public func speechChunks(from audio: [TranscriptionAudio], settings: TranscriptionSettings) async throws -> [TranscriptionAudio] {
        guard settings.cloud?.protocolKind.usesSpeechChunks == true else { return audio }
        return try audio.flatMap { try SpeechAudioChunker.chunks(from: $0) }
    }

    public func transcribe(mediaID: UUID, audio: TranscriptionAudio, settings: TranscriptionSettings,
                           context: TranscriptionRunContext,
                           progress: @escaping @Sendable (TranscriptionProgress) -> Void) async throws -> TranscriptionEvidence {
        let provider: any TranscriptionProvider
        switch settings.provider {
        case .tinyASR:
            provider = try TinyASRTranscriptionProvider(settings: settings, store: tinyStore, progress: progress)
        case .appleSpeech:
            // Fail explicitly when unavailable instead of silently falling back to another transcription engine.
            guard #available(iOS 26, *) else { throw AppleSpeechError.unavailable }
            provider = try AppleSpeechProvider(settings: settings, progress: progress)
        case .openAICompatible:
            provider = try CloudTranscriptionProvider(
                settings: settings,
                apiKey: { try await CloudTranscriptionServiceStore.shared.apiKey(for: settings) },
                encodeAudio: { CloudEncodedAudio(data: try TranscriptionAudioUpload.flac($0), filename: "audio.flac", contentType: "audio/flac") },
                padShortAudio: { try TranscriptionAudioUpload.pcm16($0, minimumDurationMilliseconds: 1_000) },
                evidenceDirectory: evidenceDirectory, mediaID: mediaID, onProgress: progress
            )
        case .whisperKit:
            let local = try WhisperKitTranscriptionProvider(settings: settings, store: modelStore,
                evidenceDirectory: evidenceDirectory, mediaID: mediaID, onProgress: progress)
            if context.splitWindows { return try await local.transcribe(audio: audio, context: context) }
            do { return try await local.transcribe(audio: audio, context: context) }
            catch let failure as TranscriptionFailure {
                guard !failure.isCancelled, failure.storageError == nil,
                      case .invalidTiming = failure.cause as? WhisperTranscriptionError else { throw failure }
                try Task.checkCancellation()
                let splitContext = TranscriptionRunContext(lockedLanguage: context.lockedLanguage,
                                                           splitWindows: true)
                return try await local.transcribe(audio: audio, context: splitContext)
            }
        }
        return try await provider.transcribe(audio: audio, context: context)
    }
}

/// Finishing the acknowledgement lets extraction advance one block beyond the consumer.
typealias AudioBatchStream = AsyncThrowingStream<([TranscriptionAudio], AsyncStream<Void>.Continuation), Error>

extension MediaTranscriptionPipeline {
    func produceAudio(item: TaskMediaItem, settings: TranscriptionSettings, target: TranscriptionChunkRange?,
        output: AudioBatchStream.Continuation,
        progress: @escaping @Sendable (AudioExtractionProgress) -> Void) async {
        @Sendable func send(_ batch: [TranscriptionAudio]) async throws {
            let (accepted, signal) = AsyncStream<Void>.makeStream()
            output.yield((batch, signal))
            var iterator = accepted.makeAsyncIterator()
            _ = await iterator.next()
            try Task.checkCancellation()
        }
        do {
            let settledRanges = item.checkpoint?.chunks.filter(\.isSettled).map(\.range) ?? []
            try await extractBatches(item: item, progress: progress) { extracted in
                // Rebuild evicted PCM with the same 30 s opening block used for the original run.
                if let target {
                    guard let source = extracted.first(where: {
                        $0.sourceStartMilliseconds <= target.sourceStartMilliseconds &&
                        $0.sourceStartMilliseconds + $0.durationMilliseconds >= target.sourceStartMilliseconds + target.durationMilliseconds
                    }) else { return }
                    try await send([TranscriptionAudioSlicer.slice(source, range: target)])
                    return
                }
                let pending = extracted.filter { input in
                    !settledRanges.contains { $0.sourceStartMilliseconds <= input.sourceStartMilliseconds &&
                        $0.sourceStartMilliseconds + $0.durationMilliseconds >= input.sourceStartMilliseconds + input.durationMilliseconds }
                }
                guard !pending.isEmpty else { return }
                let proposed = try await self.speechChunks(from: pending, settings: settings)
                var completedIndex = 0
                var remaining: [TranscriptionAudio] = []
                for input in proposed {
                    let end = input.sourceStartMilliseconds + input.durationMilliseconds
                    var start = input.sourceStartMilliseconds
                    while completedIndex < settledRanges.count {
                        let completed = settledRanges[completedIndex]
                        let completedEnd = completed.sourceStartMilliseconds + completed.durationMilliseconds
                        if completedEnd <= start { completedIndex += 1; continue }
                        if completed.sourceStartMilliseconds >= end { break }
                        if start < completed.sourceStartMilliseconds {
                            remaining.append(try TranscriptionAudioSlicer.slice(input, range: .init(
                                sourceStartMilliseconds: start, durationMilliseconds: completed.sourceStartMilliseconds - start)))
                        }
                        start = max(start, completedEnd)
                        if start >= end { break }
                    }
                    if start < end {
                        remaining.append(try TranscriptionAudioSlicer.slice(input, range: .init(
                            sourceStartMilliseconds: start, durationMilliseconds: end - start)))
                    }
                }
                guard !remaining.isEmpty else { return }
                try await send(remaining)
            }
            output.finish()
        } catch { output.finish(throwing: error) }
    }
}
