import Foundation
import VoxlineCore
import VoxlineMedia
import VoxlineWhisperKit
import VoxlineTranslation

extension TranscriptionSettings {
    var scheduling: (extractionBlocks: Int, requests: Int) {
        guard let cloud else { return (1, 1) }
        return cloud.protocolKind.usesSpeechChunks ? (1, 4) : (2, 2)
    }
}

/// External operations of a media run. Checkpoints remain owned by the queue.
public protocol MediaTranscriptionPipeline: Sendable {
    func prewarm(_ settings: TranscriptionSettings) async
    func extract(item: TaskMediaItem, progress: @escaping @Sendable (AudioExtractionProgress) -> Void) async throws -> [TranscriptionAudio]
    func extractBatches(item: TaskMediaItem, progress: @escaping @Sendable (AudioExtractionProgress) -> Void,
                        yield: @escaping @Sendable ([TranscriptionAudio]) async throws -> Void) async throws
    func recoverRecognition(_ evidence: TranscriptionEvidence) throws -> TranscriptionEvidence?
    func speechChunks(from audio: [TranscriptionAudio], settings: TranscriptionSettings) async throws -> [TranscriptionAudio]
    func transcribe(mediaID: UUID, audio: TranscriptionAudio, settings: TranscriptionSettings, retrying: Bool,
                    progress: @escaping @Sendable (TranscriptionProgress) -> Void) async throws -> TranscriptionEvidence
}

public extension MediaTranscriptionPipeline {
    func prewarm(_ settings: TranscriptionSettings) async {}

    func extractBatches(item: TaskMediaItem, progress: @escaping @Sendable (AudioExtractionProgress) -> Void,
                        yield: @escaping @Sendable ([TranscriptionAudio]) async throws -> Void) async throws {
        try await yield(extract(item: item, progress: progress))
    }

    func recoverRecognition(_ evidence: TranscriptionEvidence) throws -> TranscriptionEvidence? {
        // Apple supplies final timestamps directly. A failed chunk has no separate
        // alignment step to replay, even when recognition finished before validation failed.
        if evidence.settings.provider == .appleSpeech { return nil }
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
    let evidenceDirectory: URL?

    public init(mediaStore: LocalMediaStore = .shared, extractor: AudioExtractor = .shared,
         modelStore: WhisperModelStore = .shared, evidenceDirectory: URL? = nil) {
        self.mediaStore = mediaStore
        self.extractor = extractor
        self.modelStore = modelStore
        self.evidenceDirectory = evidenceDirectory
    }

    public func prewarm(_ settings: TranscriptionSettings) async {
        guard settings.provider == .whisperKit else { return }
        // Speculative only. The provider retries on demand and records any failure with evidence.
        try? await modelStore.load(modelID: settings.modelID)
    }

    public func extract(item: TaskMediaItem, progress: @escaping @Sendable (AudioExtractionProgress) -> Void) async throws -> [TranscriptionAudio] {
        try await extract(item: item, progress: progress, onChunk: nil)
    }

    public func extractBatches(item: TaskMediaItem, progress: @escaping @Sendable (AudioExtractionProgress) -> Void,
                               yield: @escaping @Sendable ([TranscriptionAudio]) async throws -> Void) async throws {
        _ = try await extract(item: item, progress: progress, onChunk: { try await yield([$0]) })
    }

    private func extract(item: TaskMediaItem, progress: @escaping @Sendable (AudioExtractionProgress) -> Void,
                         onChunk: (@Sendable (TranscriptionAudio) async throws -> Void)?) async throws -> [TranscriptionAudio] {
        guard let media = item.media else { throw TaskValidationError.unassociatedMedia(item.id) }
        guard let bookmark = try await mediaStore.resolve(mediaID: item.id, identity: media) else {
            throw QueueError.unavailable(String(localized: "找不到本机媒体文件，请在详情中重新关联。", bundle: voxlineLocalizationBundle))
        }
        // Extraction verifies the selected track and content before reusing or producing PCM.
        let result = try await extractor.extract(mediaURL: bookmark.url, mediaID: item.id, identity: media, onChunk: onChunk, onProgress: progress)
        if bookmark.isStale, !bookmark.isCloudOriginal {
            try? await mediaStore.save(mediaID: item.id, identity: media, url: bookmark.url)
        }
        return result.chunks
    }

    public func speechChunks(from audio: [TranscriptionAudio], settings: TranscriptionSettings) async throws -> [TranscriptionAudio] {
        guard settings.cloud?.protocolKind.usesSpeechChunks == true else { return audio }
        return try audio.flatMap { try SpeechAudioChunker.chunks(from: $0) }
    }

    public func transcribe(mediaID: UUID, audio: TranscriptionAudio, settings: TranscriptionSettings, retrying: Bool,
                    progress: @escaping @Sendable (TranscriptionProgress) -> Void) async throws -> TranscriptionEvidence {
        let provider: any TranscriptionProvider
        switch settings.provider {
        case .appleSpeech:
            #if os(iOS)
            if #available(iOS 26, *) {
                return try await AppleSpeechProvider(settings: settings, progress: progress).transcribe(audio: audio)
            }
            #endif
            throw AppleSpeechError.unavailable
        case .openAICompatible:
            let key = try await CloudTranscriptionServiceStore.shared.apiKey(for: settings)
            if settings.cloud?.protocolKind.usesSpeechChunks == true {
                provider = try AudioChatTranscriptionProvider(settings: settings, apiKey: key,
                    padShortAudio: { try TranscriptionAudioUpload.paddedToOneSecond($0) },
                    evidenceDirectory: evidenceDirectory, mediaID: mediaID, onProgress: progress)
            } else {
                provider = try OpenAITranscriptionProvider(settings: settings, apiKey: key,
                    evidenceDirectory: evidenceDirectory, mediaID: mediaID, onProgress: progress)
            }
        case .whisperKit:
            let local = try WhisperKitTranscriptionProvider(settings: settings, store: modelStore,
                evidenceDirectory: evidenceDirectory, mediaID: mediaID, onProgress: progress)
            if retrying { return try await local.transcribe(audio: audio, splitWindows: true) }
            do { return try await local.transcribe(audio: audio) }
            catch let failure as TranscriptionFailure {
                guard !failure.isCancelled, failure.storageError == nil,
                      case .invalidTiming = failure.cause as? WhisperTranscriptionError else { throw failure }
                try Task.checkCancellation()
                return try await local.transcribe(audio: audio, splitWindows: true)
            }
        }
        return try await provider.transcribe(audio: audio)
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
