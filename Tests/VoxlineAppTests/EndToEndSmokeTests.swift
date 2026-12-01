import Foundation
import Testing
import VoxlineCore
import VoxlineMedia
import VoxlineTranslation
import VoxlineWorkflow
@testable import VoxlineApp

@Suite("End-to-end pipeline smoke", .serialized) @MainActor
struct EndToEndSmokeTests {
    private struct StubTranscriptionPipeline: MediaTranscriptionPipeline {
        func transcribe(item: TaskMediaItem, parameters: TaskParameters,
                        audioStore: AudioExtractionStore,
                        onProgress: @escaping @Sendable (TranscriptionProgress) -> Void) async throws -> [TranscriptionEvidence] {
            guard let media = item.media else { throw MediaAccessError.missingFile(item.title) }
            onProgress(.readingAudio)
            let audioURL = try await audioStore.audioURL(for: item.id, identity: media)
            let chunks = try await AudioExtractor().extractChunks(from: audioURL, identity: media, audioID: item.id) { _ in }
            #expect(!chunks.isEmpty)
            let evidence = try TranscriptionEvidence(
                sourceStartMilliseconds: 0,
                durationMilliseconds: max(1000, media.durationMilliseconds),
                segments: [RawTranscriptionSegment(
                    startSeconds: 0,
                    endSeconds: Double(max(1000, media.durationMilliseconds)) / 1000.0,
                    text: "Hello world.",
                    words: [
                        RawTranscriptionWord(word: "Hello", startSeconds: 0.0, endSeconds: 0.4),
                        RawTranscriptionWord(word: " world.", startSeconds: 0.4, endSeconds: 0.9)
                    ]
                )]
            )
            return [evidence]
        }
    }

    private struct StubTranslationPipeline: SubtitleTranslationPipeline {
        func translate(settings: TranslationSettings, request: SubtitleTranslationRequest) async throws -> [TranslationBatchOutput] {
            request.inputs.map { TranslationBatchOutput(cueID: $0.id, text: "你好，世界。") }
        }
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
        let item = try TaskMediaItem(title: fixture.lastPathComponent, kind: inspection.kind, source: .associated(identity))
        let parameters = try TaskParameters(
            transcription: TranscriptionSettings(modelID: "openai_whisper-base", languageMode: .specified, languageCode: "en"),
            translation: TranslationSettings(engine: .appleTranslation, targetLanguage: "zh-Hans")
        )
        let task = ProcessingTask(title: "Smoke Task", parameters: parameters, items: [item])
        let library = TaskLibrary(tasksDirectory: root.appendingPathComponent("tasks"))
        try library.save(task)
        try await LocalMediaStore.shared.save(mediaID: item.id, identity: identity, url: fixture)

        let queue = TaskProcessingQueue(
            library: library,
            pipeline: StubTranscriptionPipeline(),
            translationPipeline: StubTranslationPipeline()
        )
        try queue.enqueue(taskID: task.id)
        await queue.waitUntilIdle()
        #expect(queue.errorMessage == nil)

        let completedTask = try #require(library.task(for: task.id))
        let completedItem = try #require(completedTask.items.first)
        #expect(completedTask.status == .completed)
        #expect(completedItem.cues.count == 1)
        #expect(completedItem.cues[0].sourceText == "Hello world.")
        #expect(completedItem.cues[0].translationText == "你好，世界。")

        let proofreading = ProofreadingSession(previewKind: .bilingual)
        proofreading.updateSubtitles(completedItem.cues)
        let cue = try #require(completedItem.cues.first)
        proofreading.beginEditing(cue)
        proofreading.translationDraft = "你好，世界！（已校对）"
        try proofreading.saveEditing(in: completedItem) { edited, original in
            try library.updateItem(edited, taskID: task.id, comparedTo: original)
        }
        let editedItem = try #require(library.task(for: task.id)?.items.first)
        #expect(editedItem.cues[0].translationText == "你好，世界！（已校对）")

        let srtURL = root.appendingPathComponent("smoke.srt")
        try SubtitleExporter.export(editedItem.cues, kind: .bilingual, to: srtURL)
        let srtContent = try String(contentsOf: srtURL, encoding: .utf8)
        #expect(srtContent.contains("Hello world."))
        #expect(srtContent.contains("你好，世界！（已校对）"))
    }
}
