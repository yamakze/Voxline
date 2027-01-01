import Foundation
import AVFoundation
import Testing
import VoxlineCore
import VoxlineMedia
import VoxlineTinyASR
import VoxlineWhisperKit
import VoxlineTranslation
@testable import VoxlineWorkflow

@Suite("Sequential task execution", .serialized)
@MainActor
struct TaskProcessingQueueTests {
    private func fixture(count: Int = 2) throws -> (URL, TaskLibrary, ProcessingTask) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = TaskLibrary(tasksDirectory: directory)
        let media = try MediaIdentity(fileName: "fixture.wav", byteCount: 42, fingerprint: String(repeating: "a", count: 64),
            durationMilliseconds: 4000, audioTrackID: 1)
        let task = ProcessingTask(items: (0..<count).map { index in
            .init(title: "Item \(index)", kind: .audio, source: .associated(media))
        })
        try library.save(task)
        return (directory, library, task)
    }

    @Test func previewTranscribesOnlyIntersectingAudioWithoutChangingTheTask() async throws {
        let (directory, library, task) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pipeline = ControlledPipeline(streamBlocks: true)
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        await #expect(throws: CheckpointError.incompleteWork) {
            try await queue.previewTranscription(taskID: task.id, item: task.items[0], range: 0..<4000)
        }
        #expect(await pipeline.events.isEmpty)
        var imported = task
        let item = try imported.importOriginalSubtitles(mediaID: task.items[0].id,
            entries: [.init(startMilliseconds: 0, endMilliseconds: 1000, text: "Before")],
            origin: .file(name: "fixture.srt"), comparedTo: task.items[0])
        try library.save(imported)
        let cues = try await queue.previewTranscription(taskID: task.id, item: item, range: 2000..<4000)
        #expect(cues.map(\.startMilliseconds) == [2000])
        #expect(await pipeline.settingsUsed == [task.parameters.transcription])
        let both = try await queue.previewTranscription(taskID: task.id, item: item, range: 0..<4000)
        #expect(both.map(\.startMilliseconds) == [0, 2000])
        #expect(library.task(for: task.id)?.items == imported.items)
    }

    @Test func retranscriptionReplacesOnlyConfirmedMediaAndRejectsStaleEdits() async throws {
        let (directory, library, task) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pipeline = ControlledPipeline()
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        let completed = try #require(library.task(for: task.id))
        let original = completed.items[0]
        let edited = try library.importOriginalSubtitles(.init(entries: [
            .init(startMilliseconds: 100, endMilliseconds: 500, text: "Manual")
        ], origin: .file(name: "edited.srt")), taskID: task.id, comparedTo: original, replacingExisting: true)
        #expect(throws: CheckpointError.editedCue) { try queue.retranscribe(taskID: task.id, comparedTo: original) }
        #expect(library.task(for: task.id)?.items[0] == edited)
        let before = await pipeline.events.count
        try queue.retranscribe(taskID: task.id, comparedTo: edited)
        #expect(queue.scheduledMediaIDs == [edited.id])
        #expect(library.task(for: task.id)?.items[0].cues.isEmpty == true)
        await queue.waitUntilIdle()
        let saved = try #require(TaskLibrary(tasksDirectory: directory).task(for: task.id))
        #expect(saved.items[0].hasCompletedTranscription)
        #expect(saved.items[0].importedSubtitleOrigin == nil)
        #expect(saved.items[0].cues.map(\.sourceText) == original.cues.map(\.sourceText))
        #expect(saved.items[1] == completed.items[1])
        #expect(await pipeline.events.dropFirst(before).contains { $0.hasPrefix("decode:") })
    }

    @Test func interruptedExtractionKeepsPrefixAndResumesOnlyRemainingAudio() async throws {
        let (directory, library, task) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pipeline = ControlledPipeline(interruptExtraction: true)
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        let saved = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(saved.formatVersion == ProcessingTask.currentFormatVersion)
        #expect(saved.items[0].cues.count == 1)
        #expect(saved.items[0].checkpoint?.extractionComplete == false)
        #expect(!saved.items[0].hasSourceSubtitles)
        #expect(saved.items[0].canResumeProcessing)
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        #expect(library.task(for: task.id)?.items[0].status == .completed)
        #expect(await pipeline.events.filter { $0.hasPrefix("decode:") }.count == 2)
    }

    @Test func targetedRetryRebuildsTheOriginalStreamingRangeWithoutCachedPCM() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("long.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = buffer.frameCapacity
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: source, settings: format.settings)
            let samples = try #require(buffer.floatChannelData?[0])
            for second in 0..<241 {
                samples.update(repeating: Float(second) / 256, count: 16_000)
                try file.write(from: buffer)
            }
        }
        let identity = try await MediaInspector.shared.inspect(source).identity(audioTrackID: 1)
        let item = TaskMediaItem(title: "Long", kind: .audio, source: .associated(identity))
        let bookmarks = LocalMediaStore(directory: directory.appendingPathComponent("bookmarks"))
        try await bookmarks.save(mediaID: item.id, identity: identity, url: source)
        let pipeline = ConfiguredMediaTranscriptionPipeline(mediaStore: bookmarks, extractor: AudioExtractor(directory: directory))
        let (stream, output) = AudioBatchStream.makeStream()
        let target = TranscriptionChunkRange(sourceStartMilliseconds: 30_000, durationMilliseconds: 120_000)
        async let producer: Void = pipeline.produceAudio(item: item, settings: .whisperKitBaseline, target: target, output: output) { _ in }
        var delivered: [TranscriptionAudio] = []
        for try await (batch, accepted) in stream {
            accepted.finish()
            delivered += batch
        }
        await producer
        #expect(delivered.map(\.sourceStartMilliseconds) == [30_000])
        let file = try AVAudioFile(forReading: #require(delivered.first).localURL)
        #expect(file.length == 120 * 16_000)
        try file.read(into: buffer)
        #expect(try #require(buffer.floatChannelData?[0][0]) == 30.0 / 256)
    }

    @Test func skippingFailedRangePersistsGapTranslatesRemainingCuesAndAllowsRepair() async throws {
        let (directory, library, initial) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = initial
        var parameters = task.parameters
        parameters.translation = try .init(appleSourceLanguage: "en", targetLanguage: "zh")
        try task.updateParameters(parameters)
        try library.save(task)
        let id = task.items[0].id
        let pipeline = ControlledPipeline(failFirstChunkOf: id, detectedLanguage: "ja")
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: ControlledTranslationPipeline())
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        let failed = try #require(library.task(for: task.id)?.items[0].checkpoint?.chunks.first)
        try queue.skipTranscription(taskID: task.id, mediaID: id, chunk: failed)
        await queue.waitUntilIdle()

        let reopened = TaskLibrary(tasksDirectory: directory)
        let item = try #require(reopened.task(for: task.id)?.items.first)
        let gap = try #require(item.checkpoint?.chunks.first)
        #expect(gap.isSkipped && !gap.isCompleted && gap.range == failed.range)
        #expect(!item.hasCompletedTranscription && item.status == .completed)
        #expect(item.cues.count == 1 && item.cues.allSatisfy(\.hasTranslation))
        let retry = TaskProcessingQueue(library: reopened, pipeline: pipeline, translationPipeline: ControlledTranslationPipeline())
        #expect(throws: CheckpointError.staleResult) { try retry.skipTranscription(taskID: task.id, mediaID: id, chunk: failed) }
        try retry.retryTranscription(taskID: task.id, mediaID: id, chunk: gap)
        await retry.waitUntilIdle()
        let restored = try TaskDocumentCodec.decode(Data(contentsOf: reopened.defaultURL(for: task.id))).items[0]
        #expect(await pipeline.contextsUsed.last?.lockedLanguage == "ja")
        #expect(restored.hasCompletedTranscription && restored.status == .completed)
        #expect(restored.cues.count == 2 && restored.cues.last == item.cues.last)
        #expect(await pipeline.events.filter { $0.hasPrefix("decode:") } == ["decode:\(id):0", "decode:\(id):2000", "decode:\(id):0"])
    }

    @Test func failuresContinueInOrderAndRetrySkipsCommittedChunksAndKeepsEdits() async throws {
        let (directory, library, task) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let documents = try await SharedTaskDocuments.open(directory: directory.appendingPathComponent("cloud"),
            recoveryDirectory: directory.appendingPathComponent("SyncRecovery"))
        try await library.connectSharedDocumentsAsync(documents)
        try library.save(task, at: documents.directory.appendingPathComponent(task.id.uuidString).appendingPathExtension("voxline"))
        let pipeline = ControlledPipeline(failFirstChunkOf: task.items[0].id)
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        let processed = try #require(library.task(for: task.id))
        #expect(processed.status == .partiallyFailed)
        #expect(documents.pendingURLs.isEmpty)
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id))) == processed)
        #expect(processed.items[1].status == .completed)
        let failedTranscription = processed.items[0]
        #expect(failedTranscription.checkpoint?.chunks.map(\.isCompleted) == [false, true])
        #expect(failedTranscription.extractionState == .completed)
        #expect(failedTranscription.transcriptionState == .failed)
        #expect(failedTranscription.translationState == .waiting)
        #expect(queue.errorMessage == nil)
        #expect(await pipeline.events == ["extract:\(task.items[0].id)", "decode:\(task.items[0].id):0",
            "decode:\(task.items[0].id):2000", "extract:\(task.items[1].id)",
            "decode:\(task.items[1].id):0", "decode:\(task.items[1].id):2000"])
        var edited = processed
        try #require(!edited.items[0].cues.isEmpty)
        try edited.items[0].cues[0].replaceSourceText(with: "Manual correction")
        var parameters = edited.parameters
        parameters.transcription = .init(modelID: "replacement-model", languageMode: .specified, languageCode: "ja")
        try edited.updateParameters(parameters)
        try library.save(edited)
        let unchanged = edited.items[1]
        try queue.start(taskID: task.id, mediaID: task.items[0].id)
        await queue.waitUntilIdle()
        let saved = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(saved.status == .completed)
        try #require(saved.items[0].cues.count == 2)
        #expect(saved.items[0].cues[1].sourceText == "Manual correction")
        #expect(saved.items[1] == unchanged)
        #expect(await pipeline.settingsUsed.last == parameters.transcription)
        #expect(await pipeline.events.suffix(2) == ["extract:\(task.items[0].id)", "decode:\(task.items[0].id):0"])
        #expect(throws: QueueError.noWork) { try queue.start(taskID: task.id) }
    }

    @Test(arguments: ["local-to-chat", "chat-to-local", "cloud-model-language", "chat-to-transcriptions"])
    func changedTranscriptionResumesRealAudioWithoutOverwritingCommittedEdits(route: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("speech.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 20 * 16_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData?[0])
        for index in 0..<Int(buffer.frameLength) { samples[index] = Float(sin(Double(index) * 0.1) * 0.5) }
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        let chat = TranscriptionSettings(provider: .openAICompatible, modelID: "chat-model",
            cloud: .init(serviceID: UUID(), baseURL: URL(string: "https://chat.example/v1")!, protocolKind: .geminiAudioChat))
        let cloud = TranscriptionSettings(provider: .openAICompatible, modelID: "arbitrary-asr-model",
            languageMode: .specified, languageCode: "ja",
            cloud: .init(serviceID: UUID(), baseURL: URL(string: "https://asr.example/v1")!))
        let first = route.hasPrefix("chat-") ? chat : route == "cloud-model-language"
            ? TranscriptionSettings(provider: .openAICompatible, modelID: "old-cloud-model", cloud: cloud.cloud)
            : .whisperKitBaseline
        let next = route == "local-to-chat" ? chat : ["chat-to-transcriptions", "cloud-model-language"].contains(route) ? cloud
            : TranscriptionSettings(modelID: "new-local-model", languageMode: .specified, languageCode: "en")
        let media = try await MediaInspector.shared.inspect(url).identity(audioTrackID: 1)
        var task = ProcessingTask(items: [.init(title: "Speech", kind: .audio,
            source: .associated(media))], parameters: .init(transcription: first))
        let library = TaskLibrary(tasksDirectory: directory.appendingPathComponent("tasks"))
        try library.save(task)
        let pipeline = ControlledPipeline(failFirstChunkOf: task.items[0].id, audioURL: url,
            retainCloudRecognitionOnFailure: first.provider == .openAICompatible)
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        task = try #require(library.task(for: task.id))
        let completed = try #require(task.items[0].checkpoint).chunks.filter(\.isCompleted)
        #expect(!completed.isEmpty && task.items[0].status != .completed)
        let original = try #require(task.items[0].cues.first)
        try task.items[0].editSubtitle(comparedTo: original, sourceText: "Manual source", translationText: "人工译文")
        let manual = task.items[0].cues
        try task.updateParameters(.init(transcription: next))
        try library.save(task)
        // A fresh library exercises persisted history and configuration, not just in-memory mutation.
        let reopened = TaskLibrary(tasksDirectory: library.tasksDirectory)
        let resumed = TaskProcessingQueue(library: reopened, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        let previousCalls = await pipeline.settingsUsed.count
        try resumed.start(taskID: task.id)
        await resumed.waitUntilIdle()
        let saved = try TaskDocumentCodec.decode(Data(contentsOf: reopened.defaultURL(for: task.id)))
        #expect(saved.items[0].status == .completed)
        #expect(saved.parameters.transcription == next)
        #expect(saved.items[0].checkpoint!.chunks.filter { completed.map(\.id).contains($0.id) } == completed)
        for cue in manual { #expect(saved.items[0].cues.first(where: { $0.id == cue.id }) == cue) }
        let newSettings = await pipeline.settingsUsed.dropFirst(previousCalls)
        #expect(!newSettings.isEmpty && newSettings.allSatisfy { $0 == next })
        #expect(saved.items[0].cues.allSatisfy { !$0.sourceText.contains("Old stale cloud text") })
    }

    @Test func publicationConflictKeepsProcessingRemainingMediaAndAllLocalResults() async throws {
        let (directory, library, task) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let documents = try await SharedTaskDocuments.open(directory: directory.appendingPathComponent("cloud"),
            recoveryDirectory: directory.appendingPathComponent("SyncRecovery"))
        try await library.connectSharedDocumentsAsync(documents)
        let url = documents.directory.appendingPathComponent(task.id.uuidString).appendingPathExtension("voxline")
        try library.save(task, at: url)
        let pipeline = ControlledPipeline()
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        try queue.start(taskID: task.id)
        var remote = task
        remote.title = "Other device edit"
        try TaskDocumentCodec.encode(remote).write(to: url, options: .atomic)
        await queue.waitUntilIdle()
        let local = try #require(library.task(for: task.id))
        #expect(local.status == .completed)
        #expect(local.items.allSatisfy { $0.cues.count == 2 && $0.hasCompletedTranscription })
        #expect(queue.publicationErrorMessage != nil && library.errorMessage != nil)
        #expect(queue.taskFailure == nil)
        #expect(queue.errorMessage(for: task.id) == nil)
        #expect(queue.errorMessage(for: UUID()) == nil)
        #expect(documents.pendingURLs == [url.standardizedFileURL])
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: url)) == remote)
        let restarted = TaskLibrary(tasksDirectory: directory)
        try await restarted.connectSharedDocumentsAsync(SharedTaskDocuments.open(directory: documents.directory,
            recoveryDirectory: directory.appendingPathComponent("SyncRecovery")))
        #expect(restarted.task(for: task.id) == local)
    }

    @Test func appleSpeechRestartsOnlyUnfinishedAudioWithSavedLocale() async throws {
        let (directory, library, initial) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = TranscriptionSettings(provider: .appleSpeech, modelID: TranscriptionSettings.appleSpeechModelID,
                                             languageMode: .specified, languageCode: "en-GB")
        var task = initial
        try task.updateParameters(.init(transcription: settings))
        try library.save(task)
        let first = TaskProcessingQueue(library: library, pipeline: ControlledPipeline(interruptExtraction: true),
                                        translationPipeline: TranslationNotExpected())
        try first.start(taskID: task.id)
        await first.waitUntilIdle()
        let reopened = TaskLibrary(tasksDirectory: directory)
        let pipeline = ControlledPipeline()
        let queue = TaskProcessingQueue(library: reopened, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        #expect(await pipeline.settingsUsed == [settings])
        #expect(await pipeline.events.last == "decode:\(task.items[0].id):2000")
        let saved = try #require(reopened.task(for: task.id))
        #expect(saved.items[0].status == .completed)
        #expect(saved.items[0].cues.count == 2)
    }

    @Test func appleSpeechRejectsAutomaticLanguageAndDoesNotReplayInvalidTimings() throws {
        let model = TranscriptionSettings.appleSpeechModelID
        #expect(throws: DomainValidationError.invalidAppleSpeechSettings) {
            try TranscriptionSettings(provider: .appleSpeech, modelID: model).validate()
        }
        let settings = TranscriptionSettings(provider: .appleSpeech, modelID: model,
                                             languageMode: .specified, languageCode: "en-GB")
        let input = try TranscriptionAudio(localURL: URL(fileURLWithPath: "/tmp/unused.wav"),
                                           sourceStartMilliseconds: 0, durationMilliseconds: 1000)
        var evidence = TranscriptionEvidence(settings: settings, audio: input)
        evidence.outcome = .completed
        evidence.segments = [.init(startSeconds: 2, endSeconds: 3, text: "Invalid", words: nil)]
        #expect(throws: SubtitleSegmentationError.invalidSegment(0)) {
            try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: 1000)
        }
        #expect(try ConfiguredMediaTranscriptionPipeline().recoverRecognition(evidence) == nil)
    }

    @Test func unavailableAppleSpeechDoesNotDispatchToWhisperOrCloud() async throws {
        let settings = TranscriptionSettings(provider: .appleSpeech, modelID: TranscriptionSettings.appleSpeechModelID,
                                             languageMode: .specified, languageCode: "und-ZZ")
        let input = try TranscriptionAudio(localURL: URL(fileURLWithPath: "/tmp/unused.wav"),
                                            sourceStartMilliseconds: 0, durationMilliseconds: 1000)
        do {
            _ = try await ConfiguredMediaTranscriptionPipeline().transcribe(mediaID: UUID(), audio: input,
                settings: settings, context: .init(splitWindows: true), progress: { _ in })
            Issue.record("Unexpected transcription for an unsupported locale")
        } catch let failure as TranscriptionFailure {
            #expect(failure.cause as? AppleSpeechError == .unavailable)
            #expect(failure.evidence.settings == settings)
            #expect(failure.evidence.outcome == .failed)
        }
    }

    @Test func savedCloudRecognitionRealignsAfterRestartWithoutAnotherProviderRequest() async throws {
        let (directory, library, initial) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = CloudTranscriptionServiceConfig(name: "Qwen", baseURL: URL(string: "https://asr.example/v1")!,
            modelID: "qwen3-asr-flash", protocolKind: .qwenDashScope)
        let parameters = TaskParameters(transcription: try config.settings())
        var task = initial
        try task.updateParameters(parameters)
        try task.recordStart()
        try task.items[0].initializeCheckpoint(parameters: parameters, ranges: [
            .init(sourceStartMilliseconds: 0, durationMilliseconds: 2000),
            .init(sourceStartMilliseconds: 2000, durationMilliseconds: 2000)])
        for chunk in try #require(task.items[0].checkpoint).chunks {
            let sourceID = try task.items[0].beginTranscriptionChunk(chunk.id)
            let audio = try TranscriptionAudio(localURL: directory.appendingPathComponent("audio.wav"),
                sourceStartMilliseconds: chunk.range.sourceStartMilliseconds, durationMilliseconds: 2000)
            var evidence = TranscriptionEvidence(settings: parameters.transcription, audio: audio)
            evidence.cloudResult = .init(text: "Saved recognition.", segments: nil, timingSource: .audioRange)
            evidence.failureReason = "Interrupted before alignment"
            try task.items[0].recordTranscriptionFailure(chunk.id, sourceID: sourceID,
                reason: evidence.failureReason!, evidence: evidence)
        }
        try library.save(task)
        let cacheID = ProcessingCacheEntry.ID(kind: .transcription, mediaID: task.items[0].id)
        let diagnostics = directory.appendingPathComponent("\(TranscriptionEvidenceCodec.directoryPath)/\(cacheID.mediaID)")
        try FileManager.default.createDirectory(at: diagnostics, withIntermediateDirectories: true)
        for chunk in try #require(task.items[0].checkpoint).chunks {
            guard case .failed(_, let evidence?) = chunk.state else { throw CheckpointError.invalidRecord }
            try TranscriptionEvidenceCodec.encode(evidence).write(to: diagnostics.appendingPathComponent("\(chunk.id).json"))
        }
        let storage = LocalStorageManager(library: library, applicationSupport: directory, caches: directory)
        let outcome = try await storage.clearProcessingCaches(selectedIDs: [cacheID])
        try #require(outcome.removedCount == 1 && !FileManager.default.fileExists(atPath: diagnostics.path))
        let reopened = TaskLibrary(tasksDirectory: directory)
        let pipeline = ControlledPipeline()
        let queue = TaskProcessingQueue(library: reopened, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        #expect(await pipeline.events == ["extract:\(task.items[0].id)"])
        let saved = try #require(reopened.task(for: task.id))
        #expect(saved.items[0].cues.count == 2)
        #expect(saved.items[0].status == .completed)
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: reopened.defaultURL(for: task.id))) == saved)
    }

    @Test(arguments: [0, 20, 40, 1000])
    func savedLocalRecognitionRetriesOnlyOutOfWindowAudioAndPreservesEdits(overrunMS: Int) async throws {
        let (directory, library, initial) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = initial
        try task.recordStart()
        try task.items[0].initializeCheckpoint(parameters: task.parameters, ranges: [
            .init(sourceStartMilliseconds: 0, durationMilliseconds: 2000),
            .init(sourceStartMilliseconds: 2000, durationMilliseconds: 2000)])
        let chunks = try #require(task.items[0].checkpoint).chunks
        let diagnostics = directory.appendingPathComponent("diagnostics", isDirectory: true)
        try FileManager.default.createDirectory(at: diagnostics, withIntermediateDirectories: true)
        for (index, chunk) in chunks.enumerated() {
            let sourceID = try task.items[0].beginTranscriptionChunk(chunk.id)
            let start = Double(chunk.range.sourceStartMilliseconds) / 1000
            let original = RawTranscriptionSegment(startSeconds: start, endSeconds: start + (index == 0 ? 2 : 30), text: "Saved recognition.", words: nil)
            let aligned = RawTranscriptionSegment(startSeconds: start, endSeconds: start, text: original.text,
                words: [.init(text: "Wrong words.", startSeconds: start, endSeconds: start + 2, probability: 0.9)])
            var evidence = TranscriptionEvidence(settings: task.parameters.transcription,
                audio: try .init(localURL: directory.appendingPathComponent("unused.wav"),
                    sourceStartMilliseconds: chunk.range.sourceStartMilliseconds, durationMilliseconds: 2000))
            evidence.outcome = index == 0 ? .completed : .failed
            evidence.failureReason = index == 0 ? nil : "Tail alignment collapsed"
            evidence.segments = index == 0 ? [original] : [aligned]
            evidence.windows = [.init(seekFrame: 0, frameCount: 32_000, decodedText: original.text,
                decodedTokens: [1], language: "en", skippedAsNoSpeech: false, segmentsBeforeAlignment: [original],
                alignedSegments: evidence.segments, usesSegmentTimings: false)]
            if index == 1, overrunMS > 0 {
                // Last nonempty segment is entirely in the decoder's padded tail (v12: +40 ms).
                let tail = RawTranscriptionSegment(startSeconds: 4 + Double(overrunMS) / 1000,
                    endSeconds: 5.12, text: "Outside", words: nil)
                evidence.segments = [tail]
                evidence.windows = [.init(seekFrame: 0, frameCount: 32_000, decodedText: tail.text,
                    decodedTokens: [1], language: "en", skippedAsNoSpeech: false, segmentsBeforeAlignment: [tail])]
            }
            try JSONEncoder().encode(evidence).write(to: diagnostics.appendingPathComponent("\(index).json"), options: .atomic)
            if index == 0 {
                try task.items[0].commitTranscriptionChunk(chunk.id, result: SubtitleSegmenter.segment(evidence,
                    sourceID: sourceID, mediaDurationMilliseconds: 4000))
            } else {
                try task.items[0].recordTranscriptionFailure(chunk.id, sourceID: sourceID, reason: "Word mismatch", evidence: evidence)
            }
        }
        try task.items[0].cues[0].replaceSourceText(with: "Manual correction")
        let edited = task.items[0].cues[0]
        try library.save(task)
        let savedBeforeRecovery = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(savedBeforeRecovery.items[0].checkpoint?.chunks[0] == task.items[0].checkpoint?.chunks[0])
        if case .failed(_, let evidence) = savedBeforeRecovery.items[0].checkpoint?.chunks[1].state {
            #expect(evidence?.windows.count == 1)
            #expect(evidence?.windows.first?.decodedTokens == [1])
        } else { Issue.record("Missing durable failed recognition") }
        try FileManager.default.removeItem(at: diagnostics)
        // A second independent device library receives only the shared task, with no diagnostics.
        let shared = try await SharedTaskDocuments.open(directory: directory.appendingPathComponent("shared"))
        let sharedURL = shared.directory.appendingPathComponent(task.id.uuidString).appendingPathExtension("voxline")
        try await shared.writeValidatedAsync(TaskDocumentCodec.encode(savedBeforeRecovery), to: sharedURL)
        let reopened = TaskLibrary(tasksDirectory: directory.appendingPathComponent("other-device"))
        try await reopened.connectSharedDocumentsAsync(SharedTaskDocuments.open(directory: shared.directory,
            recoveryDirectory: reopened.tasksDirectory.appendingPathComponent("SyncRecovery")))
        let pipeline = ControlledPipeline()
        let queue = TaskProcessingQueue(library: reopened, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        let mediaID = task.items[0].id
        let expected = ["extract:\(mediaID)"] + (overrunMS > 0 ? ["decode:\(mediaID):2000"] : [])
        #expect(await pipeline.events == expected)
        let saved = try TaskDocumentCodec.decode(Data(contentsOf: reopened.defaultURL(for: task.id)))
        #expect(saved.items[0].cues[0] == edited)
        #expect(saved.items[0].checkpoint?.chunks.first == task.items[0].checkpoint?.chunks.first)
        let recovered = try #require(saved.items[0].cues.dropFirst().first)
        #expect(recovered.sourceText == (overrunMS > 0 ? "Keep." : "Saved recognition."))
        #expect(recovered.endMilliseconds <= 4000)
        #expect(saved.items[0].checkpoint?.chunks.allSatisfy(\.isCompleted) == true)
        #expect(saved.items[0].status == .completed)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXLINE_RECOVERY_TASK_PATH"] != nil))
    func realSavedTaskRecoversOnlyFailedAlignment() async throws {
        let source = try #require(ProcessInfo.processInfo.environment["VOXLINE_RECOVERY_TASK_PATH"])
        var task = try TaskDocumentCodec.decode(Data(contentsOf: URL(fileURLWithPath: source)))
        var parameters = task.parameters
        parameters.translation = nil
        try task.updateParameters(parameters)
        let originalCues = task.items[0].cues
        let originalChunks = try #require(task.items[0].checkpoint).chunks
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ProcessInfo.processInfo.environment["VOXLINE_RECOVERY_PCM"].map { URL(fileURLWithPath: $0) }
        let model = ProcessInfo.processInfo.environment["VOXLINE_MODEL_DIRECTORY"].map { URL(fileURLWithPath: $0) }
        let library = TaskLibrary(tasksDirectory: root)
        try library.save(task)
        let pipeline = SavedRangesPipeline(ranges: originalChunks.map(\.range), cache: cache, model: model, diagnostics: root)
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        let saved = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        let completed = try #require(saved.items[0].checkpoint).chunks
        #expect(completed.allSatisfy { $0.isCompleted })
        for chunk in originalChunks where chunk.isCompleted {
            #expect(completed.first(where: { $0.id == chunk.id }) == chunk)
        }
        for cue in originalCues { #expect(saved.items[0].cues.first(where: { $0.id == cue.id }) == cue) }
        let requests = await pipeline.requests
        #expect(requests == (cache == nil ? [] : originalChunks.filter { !$0.isCompleted }.map { $0.range.sourceStartMilliseconds }))
        #expect(saved.items[0].cues.count > originalCues.count)
        if let opening = originalChunks.first, !opening.isCompleted, opening.range.sourceStartMilliseconds == 0 {
            #expect(try #require(saved.items[0].cues.first).startMilliseconds < opening.range.durationMilliseconds)
        }
        #expect(saved.items[0].status == .completed)
        print("SAVED_TASK_RECOVERY completed=\(completed.count) retainedCues=\(originalCues.count) totalCues=\(saved.items[0].cues.count) firstStart=\(saved.items[0].cues.first?.startMilliseconds ?? -1) requests=\(requests)")
    }

    @Test func itemCancellationWaitsForOldInferenceAndContinuesOtherMedia() async throws {
        let (directory, library, task) = try fixture(count: 3)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pipeline = ControlledPipeline(holdFirstDecode: true)
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        try queue.start(taskID: task.id)
        await pipeline.waitForHeldDecode()
        await #expect(throws: CheckpointError.workRunning) { try await library.deleteAsync(taskID: task.id) }
        #expect(FileManager.default.fileExists(atPath: library.defaultURL(for: task.id).path))
        try queue.cancel(mediaID: task.items[0].id)
        try queue.cancel(mediaID: task.items[2].id)
        #expect(queue.isCancelling)
        #expect(throws: QueueError.busy) { try queue.start(taskID: task.id, mediaID: task.items[0].id) }
        // This operation deliberately ignores cancellation until released, like a late SDK callback.
        await pipeline.releaseDecode()
        await queue.waitUntilIdle()
        let cancelled = try #require(library.task(for: task.id))
        #expect(cancelled.items[0].status == .cancelled)
        #expect(cancelled.items[0].cues.isEmpty)
        #expect(cancelled.items[1].status == .completed)
        #expect(cancelled.items[2].status == .cancelled)
        #expect(await !pipeline.events.contains("extract:\(task.items[2].id)"))
        if case .cancelled(let evidence) = cancelled.items[0].checkpoint?.chunks[0].state {
            #expect(evidence?.segments.first?.text == "Keep.")
        } else { Issue.record("Cancelled evidence missing") }
        try queue.start(taskID: task.id, mediaID: task.items[0].id)
        await queue.waitUntilIdle()
        #expect(library.task(for: task.id)?.items[0].status == .completed)
    }

    @Test func taskCancellationStopsWaitingMediaAndCanResume() async throws {
        let (directory, library, task) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pipeline = ControlledPipeline(holdFirstDecode: true)
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        var finishes = 0
        queue.onFinish = { [weak queue] in
            #expect(queue?.taskID == nil && queue?.mediaID == nil && queue?.isCancelling == false)
            finishes += 1
        }
        try queue.start(taskID: task.id)
        await pipeline.waitForHeldDecode()
        try queue.cancel()
        #expect(finishes == 0)
        await pipeline.releaseDecode()
        await queue.waitUntilIdle()
        #expect(finishes == 1)
        #expect(library.task(for: task.id)?.items.allSatisfy { $0.status == .cancelled } == true)
        #expect(await !pipeline.events.contains("extract:\(task.items[1].id)"))
        let reopenedLibrary = TaskLibrary(tasksDirectory: directory)
        #expect(reopenedLibrary.task(for: task.id)?.items.allSatisfy { $0.status == .cancelled } == true)
        let resumedQueue = TaskProcessingQueue(library: reopenedLibrary, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        try resumedQueue.start(taskID: task.id)
        await resumedQueue.waitUntilIdle()
        #expect(reopenedLibrary.task(for: task.id)?.status == .completed)
    }

    @Test func cancellationWriteFailureStillStopsActualWorkAndWaitingMedia() async throws {
        let (directory, library, task) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pipeline = ControlledPipeline(holdFirstDecode: true)
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        var finishes = 0
        queue.onFinish = { finishes += 1 }
        try queue.start(taskID: task.id)
        await pipeline.waitForHeldDecode()
        let originalURL = library.defaultURL(for: task.id)
        let originalData = try Data(contentsOf: originalURL)
        let blockedURL = directory.appendingPathComponent("occupied.voxline")
        try FileManager.default.createDirectory(at: blockedURL, withIntermediateDirectories: false)
        library.register(try #require(library.task(for: task.id)), at: blockedURL)

        #expect(throws: (any Error).self) { try queue.cancel() }
        #expect(queue.isCancelling)
        #expect(queue.errorMessage(for: task.id)?.isEmpty == false)
        #expect(queue.errorMessage(for: UUID()) == nil)
        #expect(finishes == 0)
        #expect(throws: QueueError.busy) { try queue.start(taskID: task.id) }
        await pipeline.releaseDecode()
        await queue.waitUntilIdle()
        #expect(finishes == 1)
        #expect(queue.taskID == nil)
        #expect(queue.errorMessage(for: task.id) != nil)
        #expect(queue.errorMessage(for: UUID()) == nil)
        #expect(await !pipeline.events.contains("extract:\(task.items[1].id)"))
        #expect(try Data(contentsOf: originalURL) == originalData)

        let interrupted = try #require(library.task(for: task.id))
        library.register(interrupted, at: originalURL)
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        #expect(finishes == 2)
        #expect(queue.taskFailure == nil)
        #expect(queue.publicationErrorMessage == nil)
        #expect(library.task(for: task.id)?.status == .completed)
    }

    @Test func writeFailureStopsSchedulingAndPreservesLatestSavedEdits() async throws {
        let (directory, library, task) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pipeline = ControlledPipeline(holdStartMilliseconds: 2000)
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        try queue.start(taskID: task.id)
        await pipeline.waitForHeldDecode()
        let originalURL = library.defaultURL(for: task.id)
        var edited = try #require(library.task(for: task.id))
        let originalItem = edited.items[0]
        try edited.items[0].editSubtitle(comparedTo: originalItem.cues[0], sourceText: "Saved correction", translationText: "")
        try library.updateItem(edited.items[0], taskID: task.id, comparedTo: originalItem)
        let originalData = try Data(contentsOf: originalURL)
        let blockedURL = directory.appendingPathComponent("occupied.voxline")
        try FileManager.default.createDirectory(at: blockedURL, withIntermediateDirectories: false)
        library.register(edited, at: blockedURL)
        await pipeline.releaseDecode()
        await queue.waitUntilIdle()
        #expect(queue.errorMessage != nil)
        let interrupted = try #require(library.task(for: task.id))
        #expect(interrupted.items[0].status == .interrupted(stage: .transcription))
        #expect(interrupted.items[0].cues.count == 1)
        #expect(interrupted.items[0].cues[0].sourceText == "Saved correction")
        #expect(try Data(contentsOf: originalURL) == originalData)
        #expect(await !pipeline.events.contains("extract:\(task.items[1].id)"))
        library.register(interrupted, at: originalURL)
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        #expect(library.task(for: task.id)?.status == .completed)
        #expect(library.task(for: task.id)?.items[0].cues[0].sourceText == "Saved correction")
    }

    @Test func unfinishedRangesCanBeReplannedAndMissingTranslationServiceIsExplicit() async throws {
        let (directory, library, initial) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = initial
        try task.recordStart()
        try task.items[0].initializeCheckpoint(parameters: task.parameters,
            ranges: [.init(sourceStartMilliseconds: 0, durationMilliseconds: 4000)])
        task.items[0].status = .interrupted(stage: .transcription)
        try library.save(task)
        let queue = TaskProcessingQueue(library: library, pipeline: ControlledPipeline(), translationPipeline: UnavailableServicePipeline())
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        #expect(library.task(for: task.id)?.items[0].status == .completed)
        #expect(library.task(for: task.id)?.items[1].status == .completed)
        var configured = ProcessingTask(items: initial.items)
        var parameters = configured.parameters
        parameters.translation = try TranslationSettings(baseURL: URL(string: "https://example.com/v1")!, modelID: "test", targetLanguage: "zh", serviceID: UUID())
        try configured.updateParameters(parameters)
        try library.save(configured)
        try queue.start(taskID: configured.id)
        await queue.waitUntilIdle()
        #expect(library.task(for: configured.id)?.items[0].status == .failed(reason: TranslationServiceError.unknownService.localizedDescription))
        #expect(library.task(for: configured.id)?.items[1].status == .needsTranslation)
    }

    @Test func manualTimingOverlapKeepsEditAndCompletesRecognitionWhileOtherMediaContinue() async throws {
        let (directory, library, task) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pipeline = ControlledPipeline(holdStartMilliseconds: 2000)
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        try queue.start(taskID: task.id)
        await pipeline.waitForHeldDecode()
        var edited = try #require(library.task(for: task.id))
        edited.items[0].cues[0].endMilliseconds = 2500
        try library.save(edited)
        await pipeline.releaseDecode()
        await queue.waitUntilIdle()
        let result = try #require(library.task(for: task.id))
        #expect(result.status == .completed)
        #expect(result.items[0].cues[0].endMilliseconds == 2500)
        #expect(result.items[0].cues[1].sourceText == "Keep.")
        #expect(result.items[0].checkpoint?.chunks[1].isCompleted == true)
        #expect(result.items[1].status == .completed)
        #expect(queue.errorMessage == nil)
    }

    @Test func cloudTranslationCommitsStablePrefixWhileFinalSpeechRequestIsPending() async throws {
        let (directory, library, original) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        let endpoint = URL(string: "https://test.example/v1")!
        var task = original
        try task.updateParameters(.init(transcription: .init(provider: .openAICompatible, modelID: "asr",
            cloud: .init(serviceID: UUID(), baseURL: endpoint)), translation: try .init(baseURL: endpoint,
            modelID: "text", targetLanguage: "zh", serviceID: UUID(), batchSize: 1)))
        try library.save(task)
        let audio = ControlledPipeline(holdStartMilliseconds: 3500, chunkCount: 8)
        let translation = ControlledTranslationPipeline(concurrent: true)
        let queue = TaskProcessingQueue(library: library, pipeline: audio, translationPipeline: translation)
        try queue.start(taskID: task.id)
        await audio.waitForHeldDecode()
        for _ in 0..<200 where library.task(for: task.id)?.items[0].cues.first?.hasTranslation != true {
            try await Task.sleep(for: .milliseconds(5))
        }
        let prefix = library.task(for: task.id)?.items[0].cues ?? []
        await audio.releaseDecode()
        await queue.waitUntilIdle()
        #expect(prefix.first?.hasTranslation == true)
        #expect(prefix.suffix(2).allSatisfy { !$0.hasTranslation })
        let saved = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(saved.status == .completed)
        #expect(await translation.requests.flatMap { $0 }.count == 8)
        #expect(saved.items[0].cues.count == 8)
    }

    @Test func slidingRequestsRefillBeforeFirstReplyAndCommitInTimelineOrder() async throws {
        let (directory, library, original) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        let endpoint = URL(string: "https://test.example/v1")!
        var task = original
        try task.updateParameters(.init(transcription: .init(provider: .openAICompatible, modelID: "asr",
            cloud: .init(serviceID: UUID(), baseURL: endpoint)), translation: try .init(baseURL: endpoint,
            modelID: "text", targetLanguage: "zh", serviceID: UUID(), batchSize: 1)))
        try library.save(task)
        let audio = ControlledPipeline(holdFirstDecode: true, streamBlocks: true, chunkCount: 4)
        let translation = ControlledTranslationPipeline(holdFirstCall: true, concurrent: true)
        let queue = TaskProcessingQueue(library: library, pipeline: audio, translationPipeline: translation)
        try queue.start(taskID: task.id)
        await audio.waitForHeldDecode()
        for _ in 0..<200 where await audio.settingsUsed.count < 4 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await audio.settingsUsed.count == 4)
        #expect(library.task(for: task.id)?.items[0].cues.isEmpty == true)
        await audio.releaseDecode()
        await translation.waitForRequest()
        for _ in 0..<200 where await translation.requests.count < 4 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await translation.requests.count == 4)
        await translation.releaseRequest()
        await queue.waitUntilIdle()
        let saved = try #require(library.task(for: task.id))
        #expect(saved.items[0].cues.map(\.startMilliseconds) == [0, 1000, 2000, 3000])
        #expect(saved.status == .completed)
    }

    @Test(arguments: [401, 403, 429, 503])
    func serviceRejectionStopsNewUploadsButCommitsInFlightSuccess(status: Int) async throws {
        let (directory, library, original) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = original
        try task.updateParameters(.init(transcription: .init(provider: .openAICompatible, modelID: "asr",
            cloud: .init(serviceID: UUID(), baseURL: URL(string: "https://test.example/v1")!))))
        try library.save(task)
        let audio = ControlledPipeline(failFirstChunkOf: task.items[0].id, holdStartMilliseconds: 1000,
                                       chunkCount: 4, rejection: status)
        let queue = TaskProcessingQueue(library: library, pipeline: audio, translationPipeline: TranslationNotExpected())
        try queue.start(taskID: task.id)
        await audio.waitForHeldDecode()
        // A successful response arriving before the rejection can legitimately refill the upload window.
        for _ in 0..<200 where queue.taskFailure == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(queue.taskFailure != nil)
        await audio.releaseDecode()
        await queue.waitUntilIdle()
        let saved = try #require(library.task(for: task.id))
        #expect(saved.items[0].cues.map(\.startMilliseconds) == [1000])
        #expect(await audio.settingsUsed.count == 2)
        #expect(saved.items[1].status == .pending)
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        #expect(await audio.settingsUsed.count == 9)
        #expect(library.task(for: task.id)?.status == .completed)
    }

    @Test(arguments: [true, false])
    func localBlockingErrorStopsRemainingChunksAndMediaThenRecovers(streamBlocks: Bool) async throws {
        let (directory, library, original) = try fixture(count: 2)
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = original
        try task.updateParameters(.init(transcription: .init(provider: .tinyASR,
            modelID: TranscriptionSettings.tinyASRModelID, languageMode: .specified, languageCode: "en")))
        try library.save(task)
        let audio = ControlledPipeline(failFirstChunkOf: task.items[0].id, streamBlocks: streamBlocks,
                                       chunkCount: 4, blockingCause: TinyASRError.missingPack)
        let queue = TaskProcessingQueue(library: library, pipeline: audio, translationPipeline: TranslationNotExpected())
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        let blocked = try #require(library.task(for: task.id))
        #expect(queue.taskFailure?.message == TinyASRError.missingPack.localizedDescription)
        #expect(await audio.settingsUsed.count == 1)
        #expect(blocked.items[0].status == .failed(reason: TinyASRError.missingPack.localizedDescription))
        #expect(blocked.items[1].status == .pending)
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        #expect(await audio.settingsUsed.count == 9)
        #expect(library.task(for: task.id)?.status == .completed)
    }

    @Test func cloudRequestsOverlapAndCommitInTimelineOrder() async throws {
        let (directory, library, original) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        let endpoint = URL(string: "https://test.example/v1")!
        var task = original
        try task.updateParameters(.init(transcription: .init(provider: .openAICompatible, modelID: "asr",
            cloud: .init(serviceID: UUID(), baseURL: endpoint)), translation: try .init(baseURL: endpoint,
            modelID: "text", targetLanguage: "zh", serviceID: UUID(), batchSize: 1)))
        try library.save(task)
        let pipeline = ControlledPipeline(holdFirstDecode: true)
        let translation = ControlledTranslationPipeline(holdFirstCall: true, concurrent: true)
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: translation)
        try queue.start(taskID: task.id)
        await pipeline.waitForHeldDecode()
        for _ in 0..<100 where await pipeline.settingsUsed.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await pipeline.settingsUsed.count == 2)
        await pipeline.releaseDecode()
        await translation.waitForRequest()
        for _ in 0..<100 where await translation.requests.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await translation.requests.count == 2)
        await translation.releaseRequest()
        await queue.waitUntilIdle()
        let saved = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(saved.items[0].cues.map(\.startMilliseconds) == [0, 2000])
        #expect(saved.items[0].status == .completed)
    }

    @Test func concurrentTranslationRetainsSuccessfulSiblingWhenOneRequestFails() async throws {
        let (directory, library, original) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = original
        var parameters = task.parameters
        parameters.translation = try .init(baseURL: URL(string: "https://test.example/v1")!, modelID: "text",
            targetLanguage: "zh", serviceID: UUID(), batchSize: 1)
        try task.updateParameters(parameters)
        try library.save(task)
        let translation = ControlledTranslationPipeline(failCall: 1, concurrent: true)
        let queue = TaskProcessingQueue(library: library, pipeline: ControlledPipeline(), translationPipeline: translation)
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        let saved = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(saved.items[0].cues.filter(\.hasTranslation).count == 1)
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        #expect(await translation.requests.count == 3)
        #expect(library.task(for: task.id)?.status == .completed)
    }

    @Test(arguments: [true, false])
    func prefixTranslationRetainsContextAndOverlapsNextDecode(fail: Bool) async throws {
        let (directory, library, original) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = original
        var parameters = task.parameters
        parameters.translation = try .init(appleSourceLanguage: "en", targetLanguage: "zh", batchSize: 2)
        try task.updateParameters(parameters)
        try library.save(task)
        let audio = ControlledPipeline(holdStartMilliseconds: 2000, cuesPerChunk: 4, streamBlocks: true)
        let translation = ControlledTranslationPipeline(failCall: fail ? 1 : nil, holdFirstCall: true)
        let queue = TaskProcessingQueue(library: library, pipeline: audio, translationPipeline: translation)
        try queue.start(taskID: task.id)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if await audio.isHoldingDecode, await translation.isHoldingRequest { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await audio.isHoldingDecode, await translation.isHoldingRequest else {
            Issue.record("Prefix translation and the next decode never overlapped")
            try queue.cancel()
            await audio.releaseDecode()
            await translation.releaseRequest()
            await queue.waitUntilIdle()
            return
        }
        await translation.releaseRequest()
        for _ in 0..<100 {
            if let item = library.task(for: task.id)?.items.first,
               item.checkpoint?.translationBatches.first?.isCompleted == true || item.status.isRetryable { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let prefix = try #require(TaskLibrary(tasksDirectory: directory).task(for: task.id)).items[0]
        #expect(!prefix.hasSourceSubtitles && !prefix.canRetranslate)
        #expect(prefix.cues.count == 4)
        #expect(prefix.cues.filter(\.hasTranslation).count == (fail ? 0 : 2))
        #expect(await translation.requests == [Array(prefix.cues.prefix(2).map(\.id))])
        #expect(await translation.contextAfter == Array(prefix.cues.suffix(2).map(\.id)))
        await audio.releaseDecode()
        await queue.waitUntilIdle()
        if fail {
            #expect(await translation.requests.count == 1)
            #expect(library.task(for: task.id)?.items[0].hasSourceSubtitles == true)
            try queue.start(taskID: task.id)
            await queue.waitUntilIdle()
        }
        #expect(library.task(for: task.id)?.status == .completed)
        #expect(await audio.settingsUsed.count == 2)
        #expect(await translation.requests.count == (fail ? 5 : 4))
        let completed = try #require(library.task(for: task.id)?.items.first)
        #expect(!completed.supportsRevision)
        await #expect(throws: CheckpointError.incompatibleContext) {
            try await queue.startRetranslation(taskID: task.id, mediaID: completed.id, cueIDs: completed.cues.map(\.id), mode: .polish)
        }
        #expect(library.task(for: task.id)?.items.first == completed)
    }

    @Test func normalTranslationAndRetranslationUsePersistedCountAndPrompt() async throws {
        let (directory, library, initial) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = initial
        var parameters = task.parameters
        let settings = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!, modelID: "frozen-model",
            targetLanguage: "zh", serviceID: UUID(), batchSize: 1, systemPrompt: "保留角色称呼。")
        parameters.translation = settings
        try task.updateParameters(parameters)
        try library.save(task)
        let transcription = ControlledPipeline()
        let translation = ControlledTranslationPipeline()
        let queue = TaskProcessingQueue(library: library, pipeline: transcription, translationPipeline: translation)
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        let completed = try #require(library.task(for: task.id))
        #expect(completed.status == .completed)
        #expect(await translation.requests.map(\.count) == [1, 1, 1, 1])
        #expect(completed.items.allSatisfy { $0.checkpoint?.parameters.translation == settings })
        let reopened = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(reopened.parameters.translation == settings)
        let previousEvents = await transcription.events
        try await queue.startRetranslation(taskID: task.id, mediaID: completed.items[0].id,
            cueIDs: completed.items[0].cues.map(\.id))
        await queue.waitUntilIdle()
        #expect(await translation.requests.map(\.count) == [1, 1, 1, 1, 1, 1])
        #expect(await translation.settingsUsed.allSatisfy { $0 == settings })
        #expect(await transcription.events == previousEvents)
    }

    @Test(arguments: [SubtitleTranslationError.invalidTranslationResult, .incompleteResponse("length")])
    func malformedResponseRetriesSameSnapshotBeforeSplitting(error: SubtitleTranslationError) async throws {
        let (directory, library, initial) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = initial
        var parameters = task.parameters
        parameters.translation = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!,
            modelID: "frozen-model", targetLanguage: "zh-Hans", serviceID: UUID())
        try task.updateParameters(parameters)
        try library.save(task)
        let translation = ControlledTranslationPipeline(errors: [1: error])
        let queue = TaskProcessingQueue(library: library, pipeline: ControlledPipeline(), translationPipeline: translation)
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        let saved = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(saved.status == .completed)
        #expect(saved.items[0].checkpoint?.translationBatches.count == 1)
        #expect(await translation.requests.count == 2)
        #expect(await Set(translation.requests).count == 1)
    }

    @Test func splitTranslationPersistsSuccessfulChildAndResumesOnlyUnfinishedWork() async throws {
        let (directory, library, initial) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = initial
        var parameters = task.parameters
        parameters.translation = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!,
            modelID: "frozen-model", targetLanguage: "zh-Hans", serviceID: UUID(), batchSize: 4)
        try task.updateParameters(parameters)
        try library.save(task)
        let transcription = ControlledPipeline(cuesPerChunk: 4)
        let translation = ControlledTranslationPipeline(errors: [1: .invalidTranslationResult,
            2: .incompleteResponse("length"), 4: .invalidTranslationResult, 5: .invalidTranslationResult])
        let queue = TaskProcessingQueue(library: library, pipeline: transcription, translationPipeline: translation)
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        let failed = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        let batches = try #require(failed.items[0].checkpoint).translationBatches
        #expect(batches.map(\.isCompleted) == [true, false, false])
        try #require(batches.map { $0.inputs.count } == [0, 2, 4])
        #expect(failed.items[0].cues.filter(\.hasTranslation).count == 2)
        let requests = await translation.requests
        try #require(requests.map(\.count) == [4, 4, 2, 2, 2])
        #expect(requests[0] == requests[1])
        #expect(requests[2] + requests[3] == requests[0])
        #expect(requests[3] == requests[4])

        let reopened = TaskLibrary(tasksDirectory: directory)
        try reopened.commitCheckpoint(taskID: task.id) {
            $0.items[0].cues[0].translation = .succeeded(text: "人工译文", sourceRevision: 1)
        }
        let previousTranscription = await transcription.events
        let resumedTranslation = ControlledTranslationPipeline()
        let resumed = TaskProcessingQueue(library: reopened, pipeline: transcription, translationPipeline: resumedTranslation)
        try resumed.start(taskID: task.id)
        await resumed.waitUntilIdle()
        let saved = try TaskDocumentCodec.decode(Data(contentsOf: reopened.defaultURL(for: task.id)))
        #expect(saved.status == .completed)
        #expect(saved.items[0].cues[0].translation == .succeeded(text: "人工译文", sourceRevision: 1))
        #expect(saved.items[0].checkpoint?.translationBatches[0] == batches[0])
        #expect(await resumedTranslation.requests == [requests[3], batches[2].inputs.map(\.cueID)])
        #expect(await transcription.events == previousTranscription)
    }

    @Test(arguments: ["cancel", "source", "translation"])
    func formatRetryProtectsCancellationAndEdits(action: String) async throws {
        let (directory, library, initial) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = initial
        var parameters = task.parameters
        parameters.translation = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!,
            modelID: "frozen-model", targetLanguage: "zh-Hans", serviceID: UUID())
        try task.updateParameters(parameters)
        try library.save(task)
        let translation = ControlledTranslationPipeline(holdFirstCall: true, errors: [1: .invalidTranslationResult])
        let queue = TaskProcessingQueue(library: library, pipeline: ControlledPipeline(), translationPipeline: translation)
        try queue.start(taskID: task.id)
        await translation.waitForRequest()
        if action == "cancel" { try queue.cancel() }
        else {
            try library.commitCheckpoint(taskID: task.id) {
                if action == "source" { try $0.items[0].cues[0].replaceSourceText(with: "人工修正") }
                else { $0.items[0].cues[0].translation = .succeeded(text: "人工译文", sourceRevision: 1) }
            }
        }
        await translation.releaseRequest()
        await queue.waitUntilIdle()
        let saved = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(await translation.requests.count == 1)
        #expect(saved.items[0].status == (action == "cancel" ? .cancelled : .failed(reason: CheckpointError.editedCue.localizedDescription)))
        if action == "source" { #expect(saved.items[0].cues[0].sourceText == "人工修正") }
        if action == "translation" { #expect(saved.items[0].cues[0].translation == .succeeded(text: "人工译文", sourceRevision: 1)) }
    }

    @Test func transientFailuresPauseAfterThreeRetriesAndResumeWithoutTranscription() async throws {
        let (directory, library, initial) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = initial
        var parameters = task.parameters
        parameters.translation = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!,
            modelID: "frozen-model", targetLanguage: "zh-Hans", serviceID: UUID())
        try task.updateParameters(parameters)
        try library.save(task)
        let transcription = ControlledPipeline(cuesPerChunk: 16)
        let unavailable = SubtitleTranslationError.temporarilyUnavailable(statusCode: 503, retryAfter: nil)
        let translation = ControlledTranslationPipeline(errors: [2: unavailable, 3: unavailable, 4: unavailable, 5: unavailable])
        let waits = RetrySleepRecorder()
        let queue = TaskProcessingQueue(library: library, pipeline: transcription, translationPipeline: translation,
            retrySleep: { await waits.record($0) }, retryJitter: { 0 })
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        #expect(await waits.durations == [.seconds(5), .seconds(15), .seconds(45)])
        let paused = try #require(library.task(for: task.id))
        #expect(paused.status == .translationPaused)
        #expect(paused.items[0].status.isTranslationPaused)
        #expect(paused.items[1].status == .needsTranslation)
        #expect(paused.items[0].checkpoint?.translationBatches.map(\.isCompleted) == [true, false])
        let badge = paused.items[0]
        #expect(badge.transcriptionState == .completed && badge.translationState == .paused)
        #expect(queue.translationRetryWait == nil)
        let calls = await translation.requests
        #expect(calls.count == 5 && Array(calls[1...4]).allSatisfy { $0 == calls[1] })
        let transcriptionEvents = await transcription.events
        let reopened = TaskLibrary(tasksDirectory: directory)
        try reopened.commitCheckpoint(taskID: task.id) {
            $0.items[0].cues[0].translation = .succeeded(text: "人工译文", sourceRevision: 1)
        }
        let successfulBatch = try #require(paused.items[0].checkpoint?.translationBatches[0])
        let resumed = TaskProcessingQueue(library: reopened, pipeline: transcription, translationPipeline: translation)
        try resumed.start(taskID: task.id, mediaID: task.items[0].id)
        await resumed.waitUntilIdle()
        let completed = try TaskDocumentCodec.decode(Data(contentsOf: reopened.defaultURL(for: task.id)))
        #expect(completed.items[0].status == .completed)
        #expect(completed.items[0].cues[0].translation == .succeeded(text: "人工译文", sourceRevision: 1))
        #expect(completed.items[0].checkpoint?.translationBatches[0] == successfulBatch)
        #expect(completed.items[1] == paused.items[1])
        #expect(await translation.requests.last == calls[1])
        #expect(await transcription.events == transcriptionEvents)
    }

    @Test(arguments: [true, false])
    func retryWaitSupportsCancellationAndProtectsEdits(cancel: Bool) async throws {
        let (directory, library, initial) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = initial
        var parameters = task.parameters
        parameters.translation = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!,
            modelID: "frozen-model", targetLanguage: "zh-Hans", serviceID: UUID())
        try task.updateParameters(parameters)
        try library.save(task)
        let translation = ControlledTranslationPipeline(errors: [1: .rateLimited(retryAfter: "120")])
        let wait = RetrySleepRecorder(hold: true)
        let queue = TaskProcessingQueue(library: library, pipeline: ControlledPipeline(), translationPipeline: translation,
            retrySleep: { try await wait.sleep($0) }, retryJitter: { 0 })
        try queue.start(taskID: task.id)
        await wait.waitUntilHeld()
        let progress = try #require(queue.translationRetryWait)
        #expect(progress.attempt == 1)
        #expect(progress.label(at: progress.deadline.addingTimeInterval(-30)).contains("30"))
        #expect(await wait.durations == [.seconds(120)])
        var reopened = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        reopened.interruptRunningItems()
        #expect(reopened.items[0].status == .interrupted(stage: .translation))
        if cancel {
            try queue.cancel()
            #expect(throws: QueueError.busy) { try queue.start(taskID: task.id) }
        } else {
            try library.commitCheckpoint(taskID: task.id) { try $0.items[0].cues[0].replaceSourceText(with: "人工修正") }
        }
        await wait.release()
        await queue.waitUntilIdle()
        #expect(await translation.requests.count == 1)
        #expect(queue.translationRetryWait == nil)
        let result = try #require(library.task(for: task.id))
        if cancel { #expect(result.items[0].status == .cancelled) }
        else {
            #expect(result.items[0].status == .failed(reason: CheckpointError.editedCue.localizedDescription))
            #expect(result.items[0].cues[0].sourceText == "人工修正")
        }
    }

    @Test func cancellationInterruptsRealRetrySleepImmediately() async throws {
        let (directory, library, initial) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = initial
        var parameters = task.parameters
        parameters.translation = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!,
            modelID: "frozen-model", targetLanguage: "zh-Hans", serviceID: UUID())
        try task.updateParameters(parameters)
        try library.save(task)
        let translation = ControlledTranslationPipeline(errors: [1: .rateLimited(retryAfter: "120")])
        let queue = TaskProcessingQueue(library: library, pipeline: ControlledPipeline(), translationPipeline: translation)
        try queue.start(taskID: task.id)
        for _ in 0..<2000 {
            if queue.translationRetryWait != nil { break }
            await Task.yield()
        }
        _ = try #require(queue.translationRetryWait)
        let start = ContinuousClock.now
        try queue.cancel(mediaID: task.items[0].id)
        await queue.waitUntilIdle()
        #expect(start.duration(to: .now) < .seconds(2))
        #expect(library.task(for: task.id)?.items[0].status == .cancelled)
        #expect(await translation.requests.count == 1)
    }

    @Test func transientRetrySucceedsWithSameBatchAndServerDelay() async throws {
        let (directory, library, initial) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = initial
        var parameters = task.parameters
        parameters.translation = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!,
            modelID: "frozen-model", targetLanguage: "zh-Hans", serviceID: UUID())
        try task.updateParameters(parameters)
        try library.save(task)
        let translation = ControlledTranslationPipeline(errors: [1: .rateLimited(retryAfter: "10"),
            2: .temporarilyUnavailable(statusCode: 503, retryAfter: nil)])
        let waits = RetrySleepRecorder()
        let queue = TaskProcessingQueue(library: library, pipeline: ControlledPipeline(), translationPipeline: translation,
            retrySleep: { await waits.record($0) }, retryJitter: { 0 })
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        #expect(await waits.durations == [.seconds(10), .seconds(15)])
        #expect(library.task(for: task.id)?.status == .completed)
        #expect(await translation.requests.count == 3)
        #expect(await Set(translation.requests).count == 1)
        #expect(library.task(for: task.id)?.items[0].checkpoint?.translationBatches.count == 1)
    }

    @Test func translationFailureRetriesOnlyUncommittedBatchAndPreservesManualTranslation() async throws {
        let (directory, library, initial) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = initial
        var parameters = task.parameters
        parameters.translation = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!, modelID: "frozen-model", targetLanguage: "zh-Hans", serviceID: UUID())
        try task.updateParameters(parameters)
        try library.save(task)
        let transcription = ControlledPipeline(cuesPerChunk: 16)
        let translation = ControlledTranslationPipeline(failCall: 2)
        let queue = TaskProcessingQueue(library: library, pipeline: transcription, translationPipeline: translation)
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        let processed = try #require(library.task(for: task.id))
        #expect(processed.status == .partiallyFailed)
        #expect(processed.items[0].checkpoint?.translationBatches.map(\.isCompleted) == [true, false])
        let failedTranslation = processed.items[0]
        #expect(failedTranslation.extractionState == .completed)
        #expect(failedTranslation.transcriptionState == .completed)
        #expect(failedTranslation.translationState == .failed)
        #expect(processed.items[1].status == .completed)
        let originalBatchID = try #require(processed.items[0].checkpoint?.translationBatches[1].id)
        let previousCalls = await translation.requests
        #expect(previousCalls.map(\.count) == [30, 2, 30, 2])
        try library.commitCheckpoint(taskID: task.id) { task in
            task.items[0].cues[0].translation = .succeeded(text: "Manual translation", sourceRevision: task.items[0].cues[0].sourceRevision)
        }
        let decodingCalls = await transcription.events.filter { $0.hasPrefix("decode:") }
        try queue.start(taskID: task.id, mediaID: task.items[0].id)
        await queue.waitUntilIdle()
        let completed = try #require(library.task(for: task.id))
        #expect(completed.status == .completed)
        #expect(completed.items[0].cues[0].translation == .succeeded(text: "Manual translation", sourceRevision: 1))
        #expect(completed.items[0].checkpoint?.translationBatches[1].id == originalBatchID)
        #expect(await translation.requests.last == previousCalls[1])
        #expect(await transcription.events.filter { $0.hasPrefix("decode:") } == decodingCalls)
    }

    @Test(arguments: [true, false])
    func translationCancellationAndConcurrentSourceEditProtectCurrentText(cancel: Bool) async throws {
        let (directory, library, initial) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = initial
        var parameters = task.parameters
        parameters.translation = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!, modelID: "frozen-model", targetLanguage: "zh", serviceID: UUID())
        try task.updateParameters(parameters)
        try library.save(task)
        let translation = ControlledTranslationPipeline(holdFirstCall: true)
        let queue = TaskProcessingQueue(library: library, pipeline: ControlledPipeline(), translationPipeline: translation)
        try queue.start(taskID: task.id)
        await translation.waitForRequest()
        if cancel {
            try queue.cancel(mediaID: task.items[0].id)
            #expect(throws: QueueError.busy) { try queue.start(taskID: task.id) }
        } else {
            try library.commitCheckpoint(taskID: task.id) { try $0.items[0].cues[0].replaceSourceText(with: "Current edited source") }
        }
        await translation.releaseRequest()
        await queue.waitUntilIdle()
        let stopped = try #require(library.task(for: task.id))
        #expect(stopped.items[1].status == .completed)
        #expect(stopped.items[0].cues.allSatisfy { $0.translation == .pending })
        let stoppedTranslation = stopped.items[0]
        #expect(stoppedTranslation.extractionState == .completed)
        #expect(stoppedTranslation.transcriptionState == .completed)
        #expect(stoppedTranslation.translationState == (cancel ? .cancelled : .failed))
        if cancel { #expect(stopped.items[0].status == .cancelled) }
        else {
            #expect(stopped.items[0].status == .failed(reason: CheckpointError.editedCue.localizedDescription))
            #expect(stopped.items[0].cues[0].sourceText == "Current edited source")
        }
        try queue.start(taskID: task.id, mediaID: task.items[0].id)
        await queue.waitUntilIdle()
        #expect(library.task(for: task.id)?.status == .completed)
        if !cancel { #expect(library.task(for: task.id)?.items[0].cues[0].sourceText == "Current edited source") }
    }

    @Test(arguments: ["disjoint", "overlap", "all", "edited"])
    func revisionAfterFailedBatchPreservesOnlyUnselectedWork(scenario: String) async throws {
        let (directory, library, task, transcription) = try await translatedFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = task.items[0]
        let second = original.cues[1]
        let failed = TaskProcessingQueue(library: library, pipeline: transcription,
                                         translationPipeline: ControlledTranslationPipeline(failCall: 1))
        let oldIDs = scenario == "disjoint" ? [second.id] : original.cues.map(\.id)
        try await failed.startRetranslation(taskID: task.id, mediaID: original.id, cueIDs: oldIDs, mode: .polish)
        await failed.waitUntilIdle()
        let stopped = try #require(library.task(for: task.id)?.items.first)
        guard case .failed = stopped.status else { Issue.record("Expected failed polish"); return }
        var edited = stopped
        if scenario == "disjoint" || scenario == "edited" {
            let preview = try await failed.previewTranscription(taskID: task.id, item: stopped, range: 0..<2000)
            try edited.replaceSelection([stopped.cues[0]], with: preview)
            try library.updateItem(edited, taskID: task.id, comparedTo: stopped)
        }
        let translation = ControlledTranslationPipeline(outputText: "Revised")
        let queue = TaskProcessingQueue(library: library, pipeline: transcription, translationPipeline: translation)
        let selected = scenario == "all" ? edited.cues.map(\.id) : [edited.cues[0].id]
        try await queue.startRetranslation(taskID: task.id, mediaID: original.id, cueIDs: selected)
        await queue.waitUntilIdle()
        #expect(await translation.requests == [selected])
        let reopened = TaskLibrary(tasksDirectory: directory)
        let saved = try #require(reopened.task(for: task.id)?.items.first)
        #expect(saved.cues[0].translation == .succeeded(text: "Revised", sourceRevision: 1))
        if scenario == "all" {
            #expect(saved.status == .completed)
            #expect(saved.checkpoint?.translationBatches.allSatisfy(\.isCompleted) == true)
            return
        }
        #expect(saved.cues[1] == second)
        let remaining = try #require(saved.checkpoint?.translationBatches.first { !$0.isCompleted })
        #expect(remaining.mode == .polish && remaining.inputs.map(\.cueID) == [second.id])
        let resume = TaskProcessingQueue(library: reopened, pipeline: transcription, translationPipeline: translation)
        try resume.start(taskID: task.id, mediaID: saved.id)
        await resume.waitUntilIdle()
        #expect(await translation.requests == [selected, [second.id]])
        #expect(await translation.modesUsed == [.translate, .polish])
        #expect(reopened.task(for: task.id)?.items.first?.status == .completed)
    }

    @Test func selectedRetranslationReplacesOnlyChosenCuesAndDoesNotExtractAgain() async throws {
        let (directory, library, task, transcription) = try await translatedFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = task.items[0]
        let selectedID = original.cues[0].id
        try library.commitCheckpoint(taskID: task.id) {
            $0.items[0].cues[0].translation = .succeeded(text: "Manual correction", sourceRevision: 1)
        }
        let translation = ControlledTranslationPipeline()
        let queue = TaskProcessingQueue(library: library, pipeline: transcription, translationPipeline: translation)
        let extractionEvents = await transcription.events
        try await queue.startRetranslation(taskID: task.id, mediaID: original.id, cueIDs: [selectedID])
        await queue.waitUntilIdle()
        let saved = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(saved.status == .completed)
        #expect(await transcription.events == extractionEvents)
        #expect(await translation.requests == [[selectedID]])
        #expect(saved.items[0].checkpoint?.chunks == original.checkpoint?.chunks)
        #expect(saved.items[0].cues[1] == original.cues[1])
        #expect(saved.items[1] == task.items[1])
        #expect(saved.items[0].cues[0].translation == .succeeded(text: "Test-only translation", sourceRevision: 1))
    }

    @Test func sourceEditsKeepManualTranslationUsableUntilExplicitRetranslation() async throws {
        let (directory, library, task, transcription) = try await translatedFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = task.items[0]
        var edited = original
        try edited.editSubtitle(comparedTo: edited.cues[0], sourceText: edited.cues[0].sourceText,
                                translationText: "Keep this manual translation")
        try edited.editSubtitle(comparedTo: edited.cues[0], sourceText: "Corrected source",
                                translationText: "Keep this manual translation")
        try library.updateItem(edited, taskID: task.id, comparedTo: original)
        let translation = ControlledTranslationPipeline()
        let queue = TaskProcessingQueue(library: library, pipeline: transcription, translationPipeline: translation)
        #expect(throws: QueueError.noWork) { try queue.start(taskID: task.id, mediaID: task.items[0].id) }
        await queue.waitUntilIdle()
        #expect(TaskLibrary(tasksDirectory: directory).task(for: task.id)?.items[0].cues[0].translation
            == .succeeded(text: "Keep this manual translation", sourceRevision: 1))
        try await library.flushPendingWrites(taskID: task.id)
        let saved = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(saved.items[0].status == .completed)
        #expect(saved.items[0].cues[0].translation == .succeeded(text: "Keep this manual translation", sourceRevision: 1))
        #expect(await translation.requests.isEmpty)
        try await queue.startRetranslation(taskID: task.id, mediaID: task.items[0].id,
            cueIDs: [task.items[0].cues[0].id])
        await queue.waitUntilIdle()
        #expect(library.task(for: task.id)?.items[0].cues[0].translation == .succeeded(text: "Test-only translation", sourceRevision: 2))
    }

    @Test(arguments: [true, false])
    func retranslationKeepsLaterEditOrCancelledExistingTranslation(cancel: Bool) async throws {
        let (directory, library, task, transcription) = try await translatedFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let translation = ControlledTranslationPipeline(holdFirstCall: true)
        let queue = TaskProcessingQueue(library: library, pipeline: transcription, translationPipeline: translation)
        let mediaID = task.items[0].id
        let cueID = task.items[0].cues[0].id
        try await queue.startRetranslation(taskID: task.id, mediaID: mediaID, cueIDs: [cueID])
        await translation.waitForRequest()
        if cancel { try queue.cancel(mediaID: mediaID) }
        else {
            try library.commitCheckpoint(taskID: task.id) {
                $0.items[0].cues[0].translation = .succeeded(text: "Later manual correction", sourceRevision: 1)
            }
        }
        await #expect(throws: QueueError.busy) {
            try await queue.startRetranslation(taskID: task.id, mediaID: mediaID, cueIDs: [cueID])
        }
        await translation.releaseRequest()
        await queue.waitUntilIdle()
        let saved = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(saved.items[0].cues[0].translation == (cancel ? task.items[0].cues[0].translation : .succeeded(text: "Later manual correction", sourceRevision: 1)))
        #expect(saved.items[1] == task.items[1])
        #expect(saved.items[0].checkpoint?.chunks == task.items[0].checkpoint?.chunks)
        #expect(saved.items[0].status == (cancel ? .cancelled : .failed(reason: CheckpointError.editedCue.localizedDescription)))
        if cancel {
            try await queue.startRetranslation(taskID: task.id, mediaID: mediaID, cueIDs: [cueID], mode: .polish)
            await queue.waitUntilIdle()
            #expect(await translation.requests == [[cueID], [cueID]])
            #expect(await translation.modesUsed == [.translate, .polish])
            #expect(library.task(for: task.id)?.items.first?.status == .completed)
        }
    }

    @Test func queuePersistsWhisperLanguageAfterSpeechOnly() async throws {
        let (directory, library, _) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        let media = try MediaIdentity(fileName: "talk.wav", byteCount: 42, fingerprint: String(repeating: "a", count: 64),
            durationMilliseconds: 6_000, audioTrackID: 1)

        // 1) Local WhisperKit sequential path: silent chunk 0 cannot lock language; spoken chunk 1 locks "ja" for chunk 2.
        let localTask = ProcessingTask(items: [.init(title: "Local", kind: .audio, source: .associated(media))],
            parameters: .init(transcription: .whisperKitBaseline))
        try library.save(localTask)
        let localPipeline = ControlledPipeline(chunkCount: 3, silentFirstChunk: true, detectedLanguage: "ja")
        let localQueue = TaskProcessingQueue(library: library, pipeline: localPipeline, translationPipeline: TranslationNotExpected())
        try localQueue.start(taskID: localTask.id)
        await localQueue.waitUntilIdle()
        let localContexts = await localPipeline.contextsUsed
        #expect(localContexts.count == 3)
        #expect(localContexts[0].lockedLanguage == nil)
        #expect(localContexts[1].lockedLanguage == nil)
        #expect(localContexts[2].lockedLanguage == "ja")
        #expect(library.task(for: localTask.id)?.status == .completed)

        let saved = try #require(library.task(for: localTask.id))
        let restored = try JSONDecoder().decode(ProcessingTask.self, from: JSONEncoder().encode(saved))
        #expect(restored.items.first?.checkpoint?.lockedLanguage == "ja")
    }

    @Test func briefRetriesAndExplicitSkipKeepsFrozenTerms() async throws {
        let (directory, library, initial) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = initial
        var parameters = task.parameters
        let terms = [TranslationGlossaryEntry(source: "Keep", target: "保留")]
        parameters.translation = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!,
            modelID: "model", targetLanguage: "zh-Hans", serviceID: UUID(), enableContextBrief: true, commonGlossary: terms)
        try task.updateParameters(parameters)
        try library.save(task)
        let translation = ControlledTranslationPipeline(briefErrors: [.timeout, .invalidTranslationResult])
        let queue = TaskProcessingQueue(library: library, pipeline: ControlledPipeline(),
            translationPipeline: translation, retrySleep: { _ in })
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        #expect(await translation.briefCalls == 2)
        #expect(await translation.requests.isEmpty)
        try queue.skipBrief(taskID: task.id, mediaID: initial.items[0].id)
        await queue.waitUntilIdle()
        #expect(await translation.briefCalls == 2)
        #expect(await translation.briefsUsed.first == TranslationBrief(glossary: terms))
        let reopened = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(reopened.status == .completed)
        #expect(!reopened.items[0].needsContextBrief)
    }

    @Test func contextBriefPrepassPersistsOnceAndPolishModePassesDraftAndQualityIssues() async throws {
        let (directory, library, initial) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        var task = initial
        var parameters = task.parameters
        parameters.translation = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!,
            modelID: "model", targetLanguage: "zh-Hans", serviceID: UUID(), batchSize: 10, enableContextBrief: true)
        try task.updateParameters(parameters)
        try library.save(task)

        let brief = TranslationBrief(synopsis: "Engineering walkthrough", styleNotes: "Concise",
                                     glossary: [.init(source: "Keep", target: "保留")])
        let translation = ControlledTranslationPipeline(generatedBrief: brief, outputText: "错误的初稿文本")
        let queue = TaskProcessingQueue(library: library, pipeline: ControlledPipeline(), translationPipeline: translation)
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()

        let afterFirstPass = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(afterFirstPass.status == .completed)
        #expect(afterFirstPass.items[0].translationBrief == brief)
        #expect(await translation.briefCalls == 1)
        #expect(await translation.briefsUsed == [brief])
        #expect(await translation.modesUsed == [.translate])

        // Polish pass inspects local quality issues (glossary mismatch "Keep" -> "保留") and passes draft + issues.
        let cueIDs = afterFirstPass.items[0].cues.map(\.id)
        let polishPipeline = ControlledTranslationPipeline(generatedBrief: brief, outputText: "保留。")
        let polishQueue = TaskProcessingQueue(library: library, pipeline: ControlledPipeline(), translationPipeline: polishPipeline)
        try await polishQueue.startRetranslation(taskID: task.id, mediaID: afterFirstPass.items[0].id, cueIDs: cueIDs, mode: .polish)
        await polishQueue.waitUntilIdle()

        let polished = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(polished.status == .completed)
        #expect(await polishPipeline.briefCalls == 0)
        #expect(await polishPipeline.modesUsed == [.polish])
        #expect(await polishPipeline.draftsUsed.first == ["错误的初稿文本", "错误的初稿文本"])
        let reportedIssues = await polishPipeline.issuesUsed.first ?? []
        #expect(reportedIssues.allSatisfy { $0.contains(where: { $0.contains("保留") }) })
        #expect(polished.items[0].cues.allSatisfy { $0.translation == .succeeded(text: "保留。", sourceRevision: 1) })
    }

    private func translatedFixture() async throws -> (URL, TaskLibrary, ProcessingTask, ControlledPipeline) {
        let (directory, library, initial) = try fixture()
        var task = initial
        var parameters = task.parameters
        parameters.translation = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!, modelID: "frozen-model", targetLanguage: "zh-Hans", serviceID: UUID())
        try task.updateParameters(parameters)
        try library.save(task)
        let pipeline = ControlledPipeline()
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: ControlledTranslationPipeline())
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        return (directory, library, try #require(library.task(for: task.id)), pipeline)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXLINE_QUEUE_MEDIA"] != nil &&
                  ProcessInfo.processInfo.environment["VOXLINE_QUEUE_AUDIO"] != nil))
    func nativeMediaAndWhisperPipelinePersistsRealBatchResults() async throws {
        let environment = ProcessInfo.processInfo.environment
        let video = URL(fileURLWithPath: try #require(environment["VOXLINE_QUEUE_MEDIA"]))
        let audio = URL(fileURLWithPath: try #require(environment["VOXLINE_QUEUE_AUDIO"]))
        let models = URL(fileURLWithPath: try #require(environment["VOXLINE_MODEL_DIRECTORY"]))
        let directory = URL(fileURLWithPath: "tmp/queue-validation/\(UUID().uuidString)", isDirectory: true)
        let library = TaskLibrary(tasksDirectory: directory.appendingPathComponent("tasks"))
        let bookmarks = LocalMediaStore(directory: directory.appendingPathComponent("bookmarks"))
        let videoInspection = try await MediaInspector.shared.inspect(video)
        let audioInspection = try await MediaInspector.shared.inspect(audio)
        let videoIdentity = try videoInspection.identity(audioTrackID: #require(videoInspection.audioTracks.first { $0.isDecodable }).id)
        let audioIdentity = try audioInspection.identity(audioTrackID: #require(audioInspection.audioTracks.first { $0.isDecodable }).id)
        let parameters = TaskParameters(transcription: TranscriptionSettings(modelID: TranscriptionSettings.whisperKitBaseline.modelID,
            languageMode: .specified, languageCode: "en"))
        let task = ProcessingTask(title: "Native mixed queue validation", items: [
            .init(title: "Missing bookmark", kind: .video, source: .associated(videoIdentity)),
            .init(title: "Native video", kind: .video, source: .associated(videoIdentity)),
            .init(title: "Native audio", kind: .audio, source: .associated(audioIdentity))
        ], parameters: parameters)
        try await bookmarks.save(mediaID: task.items[1].id, identity: videoIdentity, url: video)
        try await bookmarks.save(mediaID: task.items[2].id, identity: audioIdentity, url: audio)
        try library.save(task)
        let pipeline = ConfiguredMediaTranscriptionPipeline(mediaStore: bookmarks,
            extractor: AudioExtractor(directory: directory.appendingPathComponent("audio")),
            modelStore: WhisperModelStore(directory: models))
        let queue = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        #expect(queue.errorMessage == nil)
        var reopened = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(reopened.status == .partiallyFailed)
        #expect(reopened.items[0].extractionState == .failed)
        #expect(reopened.items.dropFirst().allSatisfy {
            $0.status == .completed && !$0.cues.isEmpty && $0.checkpoint?.chunks.allSatisfy(\.isCompleted) == true
        })
        #expect(reopened.parameters == parameters)
        #expect(reopened.items.dropFirst().allSatisfy { $0.checkpoint?.parameters == parameters })
        // Paired S001 inputs contain the same six utterances. Codec packet tails
        // must not shift their word alignment by seconds.
        let videoCues = reopened.items[1].cues
        let audioCues = reopened.items[2].cues
        #expect(videoCues.count == 6 && audioCues.count == 6)
        #expect(videoCues.map(\.sourceText) == audioCues.map(\.sourceText))
        #expect(try #require(videoCues.last).startMilliseconds > 28_000)
        for (videoCue, audioCue) in zip(videoCues, audioCues) {
            #expect(abs(videoCue.startMilliseconds - audioCue.startMilliseconds) <= 300)
        }
        try reopened.items[1].cues[0].replaceSourceText(with: "Manual correction after real inference")
        try library.save(reopened)
        let preserved = Array(reopened.items.dropFirst())
        let freshLibrary = TaskLibrary(tasksDirectory: library.tasksDirectory)
        #expect(freshLibrary.task(for: task.id) == reopened)
        try await bookmarks.save(mediaID: task.items[0].id, identity: videoIdentity, url: video)
        let retryQueue = TaskProcessingQueue(library: freshLibrary, pipeline: pipeline, translationPipeline: TranslationNotExpected())
        try retryQueue.start(taskID: task.id, mediaID: task.items[0].id)
        await retryQueue.waitUntilIdle()
        let completed = try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id)))
        #expect(retryQueue.errorMessage == nil)
        #expect(completed.status == .completed)
        #expect(Array(completed.items.dropFirst()) == preserved)
        #expect(throws: QueueError.noWork) { try retryQueue.start(taskID: task.id) }
        for item in completed.items {
            let output = directory.appendingPathComponent("\(item.id).source.srt")
            try await SubtitleExporter.export(cues: item.cues, kind: .source, to: output, media: item.media)
            #expect(try String(contentsOf: output, encoding: .utf8) ==
                SubtitleExporter.generate(cues: item.cues, kind: .source, media: item.media))
        }
        print("Native mixed queue: missing bookmark failed, later video/audio completed, reload and repaired retry preserved edits; \(completed.completedCount) media, \(completed.items.reduce(0) { $0 + $1.cues.count }) cues; \(library.defaultURL(for: task.id).path)")
    }
}

/// Test-only deterministic boundary; the product singleton always uses the local native pipeline.
private actor ControlledPipeline: MediaTranscriptionPipeline {
    private let streamBlocks: Bool
    private var interruptExtraction: Bool
    private var failingMedia: UUID?
    private var holdStart: Int64?
    private var held: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    private let cuesPerChunk: Int
    private let audioURL: URL?
    private let chunkCount: Int
    private let rejection: Int?
    private let blockingCause: (any Error)?
    private let retainCloudRecognitionOnFailure: Bool
    private let silentFirstChunk: Bool
    private let detectedLanguage: String?
    private(set) var events: [String] = []
    private(set) var settingsUsed: [TranscriptionSettings] = []
    private(set) var contextsUsed: [TranscriptionRunContext] = []

    init(failFirstChunkOf: UUID? = nil, holdFirstDecode: Bool = false, holdStartMilliseconds: Int64? = nil,
         cuesPerChunk: Int = 1, audioURL: URL? = nil, retainCloudRecognitionOnFailure: Bool = false, interruptExtraction: Bool = false,
         streamBlocks: Bool = false, chunkCount: Int = 2, rejection: Int? = nil,
         blockingCause: (any Error)? = nil,
         silentFirstChunk: Bool = false, detectedLanguage: String? = nil) {
        self.chunkCount = chunkCount
        self.rejection = rejection
        self.blockingCause = blockingCause
        self.streamBlocks = streamBlocks
        self.interruptExtraction = interruptExtraction
        failingMedia = failFirstChunkOf
        holdStart = holdFirstDecode ? 0 : holdStartMilliseconds
        self.cuesPerChunk = cuesPerChunk
        self.audioURL = audioURL
        self.retainCloudRecognitionOnFailure = retainCloudRecognitionOnFailure
        self.silentFirstChunk = silentFirstChunk
        self.detectedLanguage = detectedLanguage
    }

    func extractBatches(item: TaskMediaItem, progress: @escaping @Sendable (AudioExtractionProgress) -> Void,
                        yield: @escaping @Sendable ([TranscriptionAudio]) async throws -> Void) async throws {
        let audio = try extractAudio(item: item)
        if interruptExtraction {
            interruptExtraction = false
            try await yield([audio[0]])
            throw AudioExtractionError.incompleteDecode
        }
        if streamBlocks {
            for block in audio { try await yield([block]) }
        } else { try await yield(audio) }
    }

    var isHoldingDecode: Bool { held != nil }

    func waitForHeldDecode() async {
        if held != nil { return }
        await withCheckedContinuation { observer = $0 }
    }

    func releaseDecode() {
        held?.resume()
        held = nil
    }

    private func extractAudio(item: TaskMediaItem) throws -> [TranscriptionAudio] {
        events.append("extract:\(item.id)")
        if let audioURL {
            let audio = try TranscriptionAudio(localURL: audioURL, sourceStartMilliseconds: 0, durationMilliseconds: 20_000)
            return try [0, 10_000].map { start in
                try TranscriptionAudioSlicer.slice(audio, range: .init(sourceStartMilliseconds: Int64(start), durationMilliseconds: 10_000))
            }
        }
        let length = Int64(4000 / chunkCount)
        return try (0..<chunkCount).map { index in
            try TranscriptionAudio(localURL: URL(fileURLWithPath: "/tmp/\(item.id).wav"),
                sourceStartMilliseconds: Int64(index) * length, durationMilliseconds: length)
        }
    }

    func speechChunks(from audio: [TranscriptionAudio], settings: TranscriptionSettings) async throws -> [TranscriptionAudio] {
        guard audioURL != nil else { return audio }
        return try await ConfiguredMediaTranscriptionPipeline().speechChunks(from: audio, settings: settings)
    }

    func transcribe(mediaID: UUID, audio: TranscriptionAudio, settings: TranscriptionSettings, context: TranscriptionRunContext,
                    progress: @escaping @Sendable (TranscriptionProgress) -> Void) async throws -> TranscriptionEvidence {
        let id = mediaID.uuidString
        events.append("decode:\(id):\(audio.sourceStartMilliseconds)")
        settingsUsed.append(settings)
        contextsUsed.append(context)
        if holdStart == audio.sourceStartMilliseconds {
            holdStart = nil
            await withCheckedContinuation { continuation in
                held = continuation
                observer?.resume()
                observer = nil
            }
        }
        var evidence = TranscriptionEvidence(settings: settings, audio: audio)
        let start = Double(audio.sourceStartMilliseconds) / 1000
        if silentFirstChunk && audio.sourceStartMilliseconds == 0 {
            evidence.segments = []
            evidence.detectedLanguage = "en"
        } else {
            evidence.segments = (0..<cuesPerChunk).map { index in
                .init(startSeconds: start + Double(index) * 0.12, endSeconds: start + Double(index) * 0.12 + min(0.08, Double(audio.durationMilliseconds) / 1000), text: "Keep.", words: nil)
            }
            evidence.detectedLanguage = detectedLanguage
        }
        evidence.outcome = .completed
        if failingMedia?.uuidString == id && audio.sourceStartMilliseconds == 0 {
            failingMedia = nil
            evidence.outcome = .failed
            if let rejection {
                let cause = CloudTranscriptionError.http(status: rejection, requestID: nil)
                evidence.failureReason = cause.localizedDescription
                throw TranscriptionFailure(cause: cause, evidence: evidence, evidenceURL: nil)
            }
            if let blockingCause {
                evidence.failureReason = blockingCause.localizedDescription
                throw TranscriptionFailure(cause: blockingCause, evidence: evidence, evidenceURL: nil)
            }
            evidence.failureReason = "Test alignment failure"
            if retainCloudRecognitionOnFailure {
                evidence.cloudResult = .init(text: "Old stale cloud text", segments: nil, timingSource: .audioRange)
            }
            throw TranscriptionFailure(cause: QueueError.unavailable("Test alignment failure"), evidence: evidence, evidenceURL: nil)
        }
        return evidence
    }
}

private actor ControlledTranslationPipeline: SubtitleTranslationPipeline {
    nonisolated let supportsConcurrentRequests: Bool
    private var failCall: Int?
    private let errors: [Int: SubtitleTranslationError]
    private var holdFirst: Bool
    private var held: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    private var briefErrors: [SubtitleTranslationError]
    private let generatedBrief: TranslationBrief?
    private let outputText: String
    private(set) var requests: [[UUID]] = []
    private(set) var contextAfter: [UUID] = []
    private(set) var settingsUsed: [TranslationSettings] = []
    private(set) var briefCalls = 0
    private(set) var briefsUsed: [TranslationBrief?] = []
    private(set) var modesUsed: [TranslationMode] = []
    private(set) var draftsUsed: [[String?]] = []
    private(set) var issuesUsed: [[[String]]] = []
    init(failCall: Int? = nil, holdFirstCall: Bool = false, errors: [Int: SubtitleTranslationError] = [:],
         concurrent: Bool = false, generatedBrief: TranslationBrief? = nil, outputText: String = "Test-only translation",
         briefErrors: [SubtitleTranslationError] = []) {
        self.briefErrors = briefErrors
        supportsConcurrentRequests = concurrent
        self.failCall = failCall; holdFirst = holdFirstCall; self.errors = errors
        self.generatedBrief = generatedBrief; self.outputText = outputText
    }
    var isHoldingRequest: Bool { held != nil }

    func waitForRequest() async {
        if held != nil { return }
        await withCheckedContinuation { observer = $0 }
    }
    func releaseRequest() { held?.resume(); held = nil }
    func generateBrief(settings: TranslationSettings, cues: [SubtitleCue]) async throws -> TranslationBrief? {
        briefCalls += 1
        if !briefErrors.isEmpty { throw briefErrors.removeFirst() }
        return generatedBrief
    }
    func translate(settings: TranslationSettings, request: SubtitleTranslationRequest) async throws -> [TranslationBatchOutput] {
        settingsUsed.append(settings)
        contextAfter = request.contextAfter.map(\.id)
        requests.append(request.inputs.map(\.cueID))
        briefsUsed.append(request.brief)
        modesUsed.append(request.mode)
        draftsUsed.append(request.targets.map(\.draft))
        issuesUsed.append(request.targets.map { $0.issues ?? [] })
        let call = requests.count
        if holdFirst {
            holdFirst = false
            await withCheckedContinuation { held = $0; observer?.resume(); observer = nil }
        }
        if let error = errors[call] { throw error }
        if failCall == call { throw SubtitleTranslationError.httpFailure(400) }
        return request.inputs.map { .init(cueID: $0.cueID, text: outputText) }
    }
}

private actor RetrySleepRecorder {
    private(set) var durations: [Duration] = []
    private let hold: Bool
    private var held: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    init(hold: Bool = false) { self.hold = hold }
    func record(_ duration: Duration) { durations.append(duration) }
    func sleep(_ duration: Duration) async throws {
        durations.append(duration)
        if hold { await withCheckedContinuation { held = $0; observer?.resume(); observer = nil } }
        try Task.checkCancellation()
    }
    func waitUntilHeld() async {
        if held != nil { return }
        await withCheckedContinuation { observer = $0 }
    }
    func release() { held?.resume(); held = nil }
}

private struct TranslationNotExpected: SubtitleTranslationPipeline {
    func translate(settings: TranslationSettings, request: SubtitleTranslationRequest) async throws -> [TranslationBatchOutput] {
        Issue.record("Translation was invoked for a transcription-only task")
        throw QueueError.unavailable("Unexpected translation in a transcription-only test")
    }
}

private struct UnavailableServicePipeline: SubtitleTranslationPipeline {
    func translate(settings: TranslationSettings, request: SubtitleTranslationRequest) async throws -> [TranslationBatchOutput] {
        throw TranslationServiceError.unknownService
    }
}

private actor SavedRangesPipeline: MediaTranscriptionPipeline {
    let ranges: [TranscriptionChunkRange]
    let cache: URL?
    let live: ConfiguredMediaTranscriptionPipeline?
    private(set) var requests: [Int64] = []
    init(ranges: [TranscriptionChunkRange], cache: URL?, model: URL?, diagnostics: URL) {
        self.ranges = ranges
        self.cache = cache
        live = model.map { ConfiguredMediaTranscriptionPipeline(modelStore: WhisperModelStore(directory: $0), evidenceDirectory: diagnostics) }
    }
    func extractBatches(item: TaskMediaItem, progress: @escaping @Sendable (AudioExtractionProgress) -> Void,
                        yield: @escaping @Sendable ([TranscriptionAudio]) async throws -> Void) async throws {
        let chunks = try ranges.enumerated().map { index, range in
            let url = cache?.appendingPathComponent(String(format: "%06d.wav", index)) ?? URL(fileURLWithPath: "/unused.wav")
            return try TranscriptionAudio(localURL: url, sourceStartMilliseconds: range.sourceStartMilliseconds, durationMilliseconds: range.durationMilliseconds)
        }
        try await yield(chunks)
    }
    func transcribe(mediaID: UUID, audio: TranscriptionAudio, settings: TranscriptionSettings, context: TranscriptionRunContext,
                    progress: @escaping @Sendable (TranscriptionProgress) -> Void) async throws -> TranscriptionEvidence {
        requests.append(audio.sourceStartMilliseconds)
        guard cache != nil, let live else { throw QueueError.unavailable("Saved recognition must not request inference") }
        return try await live.transcribe(mediaID: mediaID, audio: audio, settings: settings, context: context, progress: progress)
    }
}
