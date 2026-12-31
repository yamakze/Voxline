#if os(macOS)
import Foundation
import Testing
import VoxlineCore
import VoxlineMedia
@testable import VoxlineTinyASR
import VoxlineTranslation
import VoxlineWorkflow
@testable import VoxlineApp

@Suite("End-to-end pipeline smoke", .serialized) @MainActor
struct EndToEndSmokeTests {
    private struct StubTranscriptionPipeline: MediaTranscriptionPipeline {
        let base: ConfiguredMediaTranscriptionPipeline

        func extractBatches(item: TaskMediaItem, progress: @escaping @Sendable (AudioExtractionProgress) -> Void,
                            yield: @escaping @Sendable ([TranscriptionAudio]) async throws -> Void) async throws {
            try await base.extractBatches(item: item, progress: progress, yield: yield)
        }

        func transcribe(mediaID: UUID, audio: TranscriptionAudio, settings: TranscriptionSettings, context: TranscriptionRunContext,
                        progress: @escaping @Sendable (TranscriptionProgress) -> Void) async throws -> TranscriptionEvidence {
            progress(.decoding(tokenCount: 2))
            var evidence = TranscriptionEvidence(settings: settings, audio: audio)
            let endSeconds = Double(max(1000, audio.durationMilliseconds)) / 1000.0
            evidence.segments = [RawTranscriptionSegment(
                startSeconds: 0,
                endSeconds: endSeconds,
                text: "Hello world.",
                words: [
                    RawWordTiming(text: "Hello", startSeconds: 0.0, endSeconds: 0.4, probability: 0.99),
                    RawWordTiming(text: " world.", startSeconds: 0.4, endSeconds: min(0.9, endSeconds), probability: 0.99)
                ]
            )]
            evidence.outcome = .completed
            return evidence
        }
    }

    private struct StubTranslationPipeline: SubtitleTranslationPipeline {
        func translate(settings: TranslationSettings, request: SubtitleTranslationRequest) async throws -> [TranslationBatchOutput] {
            request.inputs.map { TranslationBatchOutput(cueID: $0.cueID, text: "你好，世界。") }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXLINE_TINYASR_FIXTURES"] != nil))
    func tinyASRResumesAfterInstallingMissingPack() async throws {
        let env = ProcessInfo.processInfo.environment
        let fixtures = URL(filePath: try #require(env["VOXLINE_TINYASR_FIXTURES"]))
        let audio = fixtures.appending(path: "input.wav")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TinyASRModelStore(directory: root.appending(path: "models"))
        let media = LocalMediaStore(directory: root.appending(path: "media"))
        let inspected = try await MediaInspector.shared.inspect(audio)
        let identity = try await MediaInspector.shared.confirm(inspected, audioTrackID: #require(inspected.audioTracks.first).id)
        let item = TaskMediaItem(title: "English", kind: .audio, source: .associated(identity))
        try await media.save(mediaID: item.id, identity: identity, url: audio)
        let settings = TranscriptionSettings(provider: .tinyASR, modelID: TranscriptionSettings.tinyASRModelID,
                                              languageMode: .specified, languageCode: "en")
        let task = ProcessingTask(title: "TinyASR", items: [item], parameters: .init(transcription: settings, translation: nil))
        let tasks = root.appending(path: "tasks")
        let library = TaskLibrary(tasksDirectory: tasks)
        try library.save(task)
        let pipeline = ConfiguredMediaTranscriptionPipeline(mediaStore: media, extractor: AudioExtractor(directory: root.appending(path: "pcm")),
                                                             tinyStore: store)
        let first = TaskProcessingQueue(library: library, pipeline: pipeline, translationPipeline: StubTranslationPipeline())
        try first.start(taskID: task.id)
        await first.waitUntilIdle()
        let reopened = TaskLibrary(tasksDirectory: tasks)
        let failed = try #require(reopened.task(for: task.id)?.items.first)
        guard case .failed = failed.status else { Issue.record("Expected missing pack failure"); return }
        let english = try #require(TinyASRPack.pack(for: "en"))
        if env["VOXLINE_TINYASR_LIVE"] == "1" {
            try await store.download(english)
        } else {
            for asset in [TinyASRPack.vad, english] {
                try await store.install(asset, archive: fixtures.appending(path: "archives/\(asset.id).gz"))
            }
        }
        let retry = TaskProcessingQueue(library: reopened, pipeline: pipeline, translationPipeline: StubTranslationPipeline())
        try retry.start(taskID: task.id)
        await retry.waitUntilIdle()
        let completed = try #require(reopened.task(for: task.id)?.items.first)
        #expect(completed.status == .completed)
        #expect(!completed.cues.isEmpty)
        #expect(completed.checkpoint?.transcriptionSettled == true)
        let window = Int64(500)..<min(7000, identity.durationMilliseconds)
        let preview = try await retry.previewTranscription(taskID: task.id, item: completed, range: window)
        #expect(!preview.isEmpty && preview.allSatisfy {
            $0.startMilliseconds >= window.lowerBound && $0.endMilliseconds <= window.upperBound
        })
        #expect(reopened.task(for: task.id)?.items.first == completed)
        let chinese = try #require(TinyASRPack.pack(for: "zh-Hans"))
        try await store.install(chinese, archive: fixtures.appending(path: "archives/zh.tzf.gz"))
        try await store.install(chinese, archive: fixtures.appending(path: "archives/zh.tzf.gz"))
        try await store.remove(english)
        #expect(await store.installed(chinese))
        try await store.remove(chinese)
        #expect(try await store.inventory().bytes == 0)
    }

    @Test func fixtureMediaFlowsThroughQueueProofreadingAndBilingualSRTExport() async throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("VoxlineMediaTests/Fixtures/multi-audio.mov")
        guard FileManager.default.fileExists(atPath: fixture.path) else {
            Issue.record("Missing shared media fixture at \(fixture.path)")
            return
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxline-smoke-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let inspection = try await MediaInspector.shared.inspect(fixture)
        let trackID = try #require(inspection.audioTracks.first?.id)
        let identity = try await MediaInspector.shared.confirm(inspection, audioTrackID: trackID)
        var item = TaskMediaItem(title: fixture.lastPathComponent, kind: inspection.kind, source: .unassociated)
        try item.associateMedia(identity)
        let parameters = TaskParameters(
            transcription: TranscriptionSettings(modelID: "openai_whisper-base", languageMode: .specified, languageCode: "en"),
            translation: try TranslationSettings(appleSourceLanguage: "en", targetLanguage: "zh-Hans")
        )
        let task = ProcessingTask(title: "Smoke Task", items: [item], parameters: parameters)
        let library = TaskLibrary(tasksDirectory: root.appendingPathComponent("tasks"))
        try library.save(task)

        let mediaStore = LocalMediaStore(directory: root.appendingPathComponent("media"))
        try await mediaStore.save(mediaID: item.id, identity: identity, url: fixture)
        let extractor = AudioExtractor(directory: root.appendingPathComponent("audio-cache"))

        let queue = TaskProcessingQueue(
            library: library,
            pipeline: StubTranscriptionPipeline(base: ConfiguredMediaTranscriptionPipeline(mediaStore: mediaStore, extractor: extractor)),
            translationPipeline: StubTranslationPipeline()
        )
        try queue.start(taskID: task.id)
        await queue.waitUntilIdle()
        #expect(queue.errorMessage == nil)

        let completedTask = try #require(library.task(for: task.id))
        let completedItem = try #require(completedTask.items.first)
        #expect(completedTask.status == .completed)
        #expect(completedItem.cues.count == 1)
        #expect(completedItem.cues[0].sourceText == "Hello world.")
        #expect(completedItem.cues[0].translation == .succeeded(text: "你好，世界。", sourceRevision: completedItem.cues[0].sourceRevision))

        let proofreading = ProofreadingSession(previewKind: .bilingual)
        proofreading.updateSubtitles(completedItem.cues)
        let cue = try #require(completedItem.cues.first)
        proofreading.beginEditing(cue)
        proofreading.translationDraft = "你好，世界！（已校对）"
        try proofreading.saveEditing(in: completedItem) { edited, original in
            try library.updateItem(edited, taskID: task.id, comparedTo: original)
        }
        let editedItem = try #require(library.task(for: task.id)?.items.first)
        #expect(editedItem.cues[0].translation == .succeeded(text: "你好，世界！（已校对）", sourceRevision: editedItem.cues[0].sourceRevision))

        await proofreading.retranslate(editedItem.cues, taskID: task.id, mediaID: item.id, queue: queue).value
        await queue.waitUntilIdle()
        let revised = try #require(library.task(for: task.id)?.items.first)
        #expect(revised.cues == completedItem.cues)
        #expect(proofreading.canUndo(in: revised))
        try proofreading.undo(in: revised) { updated, original in
            try library.updateItem(updated, taskID: task.id, comparedTo: original)
        }
        #expect(library.task(for: task.id)?.items.first == editedItem)
        #expect(proofreading.canUndo(in: editedItem) && proofreading.canRedo(in: editedItem))
        try proofreading.undo(in: editedItem) { updated, original in
            try library.updateItem(updated, taskID: task.id, comparedTo: original)
        }
        #expect(library.task(for: task.id)?.items.first == completedItem)
        #expect(!proofreading.canUndo(in: completedItem))
        try proofreading.redo(in: completedItem) { updated, original in
            try library.updateItem(updated, taskID: task.id, comparedTo: original)
        }
        #expect(library.task(for: task.id)?.items.first == editedItem)

        let srtURL = root.appendingPathComponent("smoke.srt")
        try await SubtitleExporter.export(cues: editedItem.cues, kind: .bilingual, to: srtURL)
        let srtContent = try String(contentsOf: srtURL, encoding: .utf8)
        #expect(srtContent.contains("Hello world."))
        #expect(srtContent.contains("你好，世界！（已校对）"))
    }
}
#endif
