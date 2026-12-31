#if os(iOS)
import AVFoundation
import Foundation
import MediaPlayer
import Testing
import VoxlineCore
import VoxlineMedia
import VoxlineTinyASR
import VoxlineWorkflow
@testable import VoxlineTranslation
@testable import VoxlineApp

@Suite("iOS local capability integration") @MainActor
struct IOSCapabilityTests {
    #if targetEnvironment(simulator)
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXLINE_TINYASR_FIXTURES"] != nil))
    func tinyASRProducesTimedWordsWithoutInventingConfidence() async throws {
        let fixtures = URL(filePath: try #require(ProcessInfo.processInfo.environment["VOXLINE_TINYASR_FIXTURES"]))
        let store = TinyASRModelStore(directory: fixtures.appending(path: "models"))
        let settings = TranscriptionSettings(provider: .tinyASR, modelID: TranscriptionSettings.tinyASRModelID,
                                              languageMode: .specified, languageCode: "en")
        let provider = try TinyASRTranscriptionProvider(settings: settings, store: store) { _ in }
        let input = try TranscriptionAudio(localURL: fixtures.appending(path: "input.wav"),
                                           sourceStartMilliseconds: 30000, durationMilliseconds: 8760)
        let result = try await provider.transcribe(audio: input, context: .empty)
        let words = result.segments.flatMap { $0.words ?? [] }
        try #require(!words.isEmpty)
        #expect(words.allSatisfy { $0.probability == nil && $0.startSeconds >= 30 && $0.endSeconds > $0.startSeconds })
    }
    #endif

    @Test func nativeListMoveIncludesPlaceholderOffsetsAndPreservesResultsAcrossRestartAndWriteFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = IOSTaskLibrary(directory: directory)
        let tasks = [ProcessingTask(title: "A"), ProcessingTask(title: "B"), ProcessingTask(title: "C")]
        for task in tasks { try library.save(task) }
        let invalidURL = directory.appendingPathComponent("invalid.voxline")
        let invalidBytes = Data("Invalid document".utf8)
        try invalidBytes.write(to: invalidURL)
        await library.load()
        let invalid = try #require(library.storage.entries.first { $0.url == invalidURL })
        let ids = tasks.map { $0.id.uuidString }
        try library.storage.reorder(entryIDs: [ids[0], invalid.id, ids[1], ids[2]])
        let originalBytes = try tasks.map { try Data(contentsOf: library.storage.defaultURL(for: $0.id)) }

        // onMove's destination is an insertion offset, including the end of the list.
        try library.moveTasks(fromOffsets: [0], toOffset: 4)
        #expect(library.tasks.map(\.id) == [tasks[1].id, tasks[2].id, tasks[0].id])
        #expect(library.storage.entries[0].id == invalid.id)
        let reopened = IOSTaskLibrary(directory: directory)
        #expect(reopened.tasks == library.tasks)
        #expect(reopened.storage.entries[0].id == invalid.id)
        try reopened.moveTasks(fromOffsets: [3], toOffset: 0)
        #expect(reopened.tasks == tasks)
        try reopened.moveTasks(fromOffsets: [0, 3], toOffset: 4)
        #expect(reopened.tasks == [tasks[1], tasks[0], tasks[2]])
        #expect(reopened.storage.entries[0].id == invalid.id)

        // A real filesystem failure must leave the last published order and documents intact.
        let orderURL = directory.appendingPathComponent("task-order.json")
        let savedOrder = try Data(contentsOf: orderURL)
        let savedIDs = reopened.storage.entries.map(\.id)
        try FileManager.default.removeItem(at: orderURL)
        try FileManager.default.createDirectory(at: orderURL, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try reopened.moveTasks(fromOffsets: [0], toOffset: 3) }
        #expect(reopened.storage.entries.map(\.id) == savedIDs)
        #expect(try FileManager.default.contentsOfDirectory(atPath: orderURL.path).isEmpty)
        for (task, bytes) in zip(tasks, originalBytes) {
            #expect(try Data(contentsOf: reopened.storage.defaultURL(for: task.id)) == bytes)
        }
        #expect(try Data(contentsOf: invalidURL) == invalidBytes)
        try FileManager.default.removeItem(at: orderURL)
        try savedOrder.write(to: orderURL)
        #expect(IOSTaskLibrary(directory: directory).tasks == reopened.tasks)
    }

    @Test func realIOSKeychainKeepsCredentialsOutOfMetadataAndPreservesFrozenConfiguration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("TranslationServices.json")
        let vault = KeychainTranslationCredentialVault(service: "dev.voxline.ios-tests.\(UUID())")
        let store = TranslationServiceStore(storageURL: file, vault: vault, autoLoad: false)
        var service = TranslationServiceConfig(name: "Device test", baseURL: URL(string: "https://example.com/v1")!,
                                              modelID: "test-model", batchSize: 7, systemPrompt: "Translate dialogue.")
        let credential = "isolated-test-\(UUID())"
        try await store.addOrUpdate(service, apiKey: credential)
        do {
            let metadata = try String(contentsOf: file, encoding: .utf8)
            #expect(!metadata.contains(credential))
            let frozen = try TranslationSettings(baseURL: service.baseURL, modelID: service.modelID,
                                                 targetLanguage: "zh-Hans", serviceID: service.id,
                                                 batchSize: service.batchSize, systemPrompt: service.systemPrompt)
            let reopened = TranslationServiceStore(storageURL: file, vault: vault, autoLoad: false)
            await reopened.load()
            #expect(reopened.errorMessage == nil)
            #expect(reopened.services == [service])
            #expect(try await reopened.apiKey(for: frozen) == credential)
            service.modelID = "new-model"; service.batchSize = 2; service.systemPrompt = "New defaults."
            try await reopened.addOrUpdate(service, apiKey: credential)
            #expect(frozen.api?.modelID == "test-model")
            #expect(frozen.batchSize == 7)
            #expect(frozen.api?.systemPrompt == "Translate dialogue.")
            service.baseURL = URL(string: "https://different.example/v1")!
            try await reopened.addOrUpdate(service, apiKey: credential)
            await #expect(throws: TranslationServiceError.changedEndpoint) { try await reopened.apiKey(for: frozen) }
            try await reopened.remove(id: service.id)
            #expect(try await vault.read(serviceID: service.id) == nil)
        } catch {
            try await vault.write(nil, serviceID: service.id)
            throw error
        }
    }

    @Test func deviceCopyUsesSharedStoreWithoutWritingImportedSourceOrStartingUnfinishedTranscription() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.voxline")
        var task = ProcessingTask(title: "Imported", items: [.init(title: "audio", kind: .audio, source: .localFile(fileName: "audio.wav"))])
        task.items[0].cues = [try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 500, sourceText: "Original")]
        let bytes = try TaskDocumentCodec.encode(task)
        try bytes.write(to: source)
        let copies = directory.appendingPathComponent("device")
        let library = IOSTaskLibrary(directory: copies)
        var imported = try await library.readImportedTask(from: source)
        try library.save(imported)
        imported.title = "Device edit"
        try library.save(imported)
        let original = imported.items[0]
        var edited = original
        try edited.editSubtitle(comparedTo: original.cues[0], sourceText: "Device correction", translationText: "校对")
        try library.storage.updateItem(edited, taskID: task.id, comparedTo: original)
        imported.items[0] = edited
        #expect(throws: TaskValidationError.taskChanged) {
            try library.storage.updateItem(original, taskID: task.id, comparedTo: original)
        }
        #expect(try Data(contentsOf: source) == bytes)
        #expect(library.storage.url(for: task.id) == copies.appendingPathComponent(task.id.uuidString).appendingPathExtension("voxline"))
        #expect(IOSTaskLibrary(directory: copies).task(task.id) == imported)
        #expect(throws: QueueError.self) { try library.startTranslation(taskID: task.id, mediaID: task.items[0].id) }
        let invalid = directory.appendingPathComponent("invalid.voxline")
        try Data(#"{"formatVersion":999}"#.utf8).write(to: invalid)
        await #expect(throws: DomainValidationError.self) { try await library.readImportedTask(from: invalid) }
        #expect(library.task(task.id) == imported)
    }

    @Test func preparedSharesKeepIndependentContentAndReleaseTheirTemporaryFiles() async throws {
        var item = TaskMediaItem(title: "clip", kind: .audio, source: .localFile(fileName: "clip.wav"))
        item.cues = [try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 500, sourceText: "Original")]
        var file: TemporaryExportFile? = try await IOSExportHelper.prepareSubtitles(for: item, kind: .source)
        let directory = try #require(file?.directory)
        var sharingFile = file
        file = nil
        #expect(try String(contentsOf: #require(sharingFile).url, encoding: .utf8).contains("Original"))

        try item.cues[0].replaceSourceText(with: "Edited")
        let next = try await IOSExportHelper.prepareSubtitles(for: item, kind: .source)
        #expect(next.directory != directory)
        #expect(try String(contentsOf: next.url, encoding: .utf8).contains("Edited"))
        #expect(try String(contentsOf: #require(sharingFile).url, encoding: .utf8).contains("Original"))
        sharingFile = nil
        #expect(!FileManager.default.fileExists(atPath: directory.path))

        let task = ProcessingTask(title: "Shared", items: [item])
        let archive = try await IOSExportHelper.prepareTaskArchive(for: task)
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: archive.url)) == task)
    }

    @Test func proofreadingNowPlayingMetadataAndBackgroundAudioPolicy() async throws {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        #expect(modes?.contains("audio") == true)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let videoURL = root.appendingPathComponent("short.mov")
        let writer = try AVAssetWriter(outputURL: videoURL, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64,
            kCVPixelBufferHeightKey as String: 64
        ])
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let pool = try #require(adaptor.pixelBufferPool)
        for frameIndex in 0..<2 {
            while !input.isReadyForMoreMediaData {
                try #require(writer.status == .writing)
                try await Task.sleep(for: .milliseconds(5))
            }
            var pixelBuffer: CVPixelBuffer?
            #expect(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess)
            let buffer = try #require(pixelBuffer)
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                memset(base, 0x80, CVPixelBufferGetBytesPerRow(buffer) * 64)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            try #require(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frameIndex * 2), timescale: 10)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed)

        let videoItem = AVPlayerItem(url: videoURL)
        await videoItem.publishProofreadingInfo(title: "Sample Clip", taskTitle: "Task A", video: true)
        #expect(videoItem.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String == "Sample Clip")
        #expect(videoItem.nowPlayingInfo?[MPMediaItemPropertyArtist] as? String == "Task A")
        let artwork = try #require(videoItem.nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
        await videoItem.publishProofreadingInfo(title: "Sample Clip", taskTitle: "Task A", video: true)
        #expect(videoItem.nowPlayingInfo?[MPMediaItemPropertyArtwork] as AnyObject === artwork)

        let audioURL = root.appendingPathComponent("note.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_000))
        pcm.frameLength = 4_000
        try AVAudioFile(forWriting: audioURL, settings: format.settings).write(from: pcm)

        let audioItem = AVPlayerItem(url: audioURL)
        await audioItem.publishProofreadingInfo(title: "Audio Note", taskTitle: "Task A", video: false)
        #expect(audioItem.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String == "Audio Note")
        #expect(audioItem.nowPlayingInfo?[MPMediaItemPropertyArtist] as? String == "Task A")
        #expect(audioItem.nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil)

        let inspection = try await MediaInspector.shared.inspect(audioURL)
        let identity = try inspection.identity(audioTrackID: #require(inspection.audioTracks.first).id)
        let item = TaskMediaItem(title: "Audio Note", kind: .audio, source: .associated(identity))
        let store = LocalMediaStore(directory: root.appendingPathComponent("bookmarks"))
        try await store.save(mediaID: item.id, identity: identity, url: audioURL)
        let playback = MediaPlaybackController(mediaStore: store)
        defer { playback.releaseMedia() }
        await playback.loadMedia(for: item)
        #expect(playback.player?.audiovisualBackgroundPlaybackPolicy == .continuesIfPossible)
    }

    #if targetEnvironment(simulator)
    @Test func simulatorRejectsAppleTranslationExplicitly() async {
        await #expect(throws: AppleSubtitleTranslationError.simulatorUnsupported) {
            try await AppleTranslationCoordinator.languagePair(sourceID: "en", targetID: "zh-Hans")
        }
    }
    #endif
}
#endif
