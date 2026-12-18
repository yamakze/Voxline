import AVFoundation
import Foundation
import Testing
import VoxlineCore
import VoxlineMedia
@testable import VoxlineApp

@Suite("Export session integration", .serialized) @MainActor
struct ExportSessionIntegrationTests {
    @Test(.timeLimit(.minutes(1))) func minimizedExportFinishesWithPlayableVideoAndSubtitleTrack() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VoxlineMediaTests/Fixtures/multi-audio.mov")
        let store = LocalMediaStore(directory: directory)
        let inspection = try await MediaInspector.shared.inspect(source)
        let identity = try inspection.identity(audioTrackID: #require(inspection.audioTracks.first).id)
        let cue = try SubtitleCue(id: UUID(), startMilliseconds: 100, endMilliseconds: 600, sourceText: "Caption")
        let item = TaskMediaItem(title: "Sample", kind: .video, source: .associated(identity), status: .completed, cues: [cue])
        try await store.save(mediaID: item.id, identity: identity, url: source)

        let shelf = VideoExportShelf()
        let session = SubtitleEmbeddingSession(item: item, task: nil, mediaStore: store)
        let file = try TemporaryExportFile(fileName: session.fileName)
        session.startExport(to: file.url, accessDirectory: file.directory, allowOverwrite: false, temporaryFile: file)
        try #require(session.isExporting)
        shelf.dismiss(.embedding(session))
        while session.isExporting { try await Task.sleep(for: .milliseconds(10)) }
        #expect(session.errorMessage == nil)
        let retained = try #require(shelf.exports.first)
        #expect(retained.session === session)
        shelf.reopen(retained)
        let asset = AVURLAsset(url: try #require(session.exportedURL))
        #expect(try await asset.load(.isPlayable))
        #expect(try await !asset.loadTracks(withMediaType: .video).isEmpty)
        #expect(try await !asset.loadTracks(withMediaType: .subtitle).isEmpty)

        let burnIn = SubtitleBurnInSession(item: item, mediaStore: store)
        burnIn.refreshPreview()
        while burnIn.isPreparing { try await Task.sleep(for: .milliseconds(10)) }
        try #require(burnIn.plan != nil && burnIn.previewImage != nil)
        burnIn.close()
        #expect(burnIn.plan == nil && burnIn.previewImage == nil)
    }

    @Test(.timeLimit(.minutes(1))) func minimizedExportRetainsItsSessionAndFailureUntilReopened() async throws {
        let shelf = VideoExportShelf()
        let item = TaskMediaItem(title: "Missing source", kind: .video, source: .unassociated)
        let session = SubtitleEmbeddingSession(item: item, task: nil)
        let file = try TemporaryExportFile(fileName: session.fileName)
        session.startExport(to: file.url, accessDirectory: file.directory, allowOverwrite: false, temporaryFile: file)
        shelf.minimize(.embedding(session))
        shelf.dismiss(.embedding(session))
        while session.isExporting { try await Task.sleep(for: .milliseconds(10)) }
        #expect(shelf.exports.count == 1)
        let retained = try #require(shelf.exports.first)
        #expect(retained.session === session)
        #expect(retained.session.errorMessage == SubtitleEmbeddingError.missingMedia.localizedDescription)
        shelf.reopen(retained)
        #expect(shelf.exports.isEmpty)
    }

    @Test func burnInSessionDefaultsAndOptionChangesResetStaleState() throws {
        var translatedCue = try SubtitleCue(
            id: UUID(),
            startMilliseconds: 0,
            endMilliseconds: 1000,
            sourceText: "Hello"
        )
        translatedCue.translation = .succeeded(text: "你好", sourceRevision: translatedCue.sourceRevision)
        let translatedItem = TaskMediaItem(title: "Sample", kind: .video, source: .unassociated, cues: [translatedCue])
        let translatedSession = SubtitleBurnInSession(item: translatedItem)
        #expect(translatedSession.options.kind == .bilingual)
        #expect(translatedSession.previewCueID == translatedCue.id)
        #expect(translatedSession.fileName == "Sample.subtitled.mp4")

        translatedSession.exportedURL = URL(fileURLWithPath: "/tmp/stale.mp4")
        translatedSession.errorMessage = "stale"
        translatedSession.options.codec = .hevc
        #expect(translatedSession.exportedURL == nil)
        #expect(translatedSession.errorMessage == nil)

        let untranslatedCue = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 1000, sourceText: "Only source")
        let sourceItem = TaskMediaItem(title: "Clip", kind: .video, source: .unassociated, cues: [untranslatedCue])
        let sourceSession = SubtitleBurnInSession(item: sourceItem)
        #expect(sourceSession.options.kind == .source)
    }

    @Test func embeddingSessionResolvesKindAndLanguageTagFromTaskParameters() throws {
        var cue = try SubtitleCue(
            id: UUID(),
            startMilliseconds: 0,
            endMilliseconds: 1200,
            sourceText: "Line"
        )
        cue.translation = .succeeded(text: "台词", sourceRevision: cue.sourceRevision)
        let item = TaskMediaItem(title: "Movie.mov", kind: .video, source: .unassociated, cues: [cue])
        let parameters = TaskParameters(
            transcription: TranscriptionSettings(modelID: "openai_whisper-base", languageMode: .specified, languageCode: "en"),
            translation: try TranslationSettings(appleSourceLanguage: "en", targetLanguage: "zh-Hans")
        )
        let task = ProcessingTask(title: "Export", items: [item], parameters: parameters)
        let session = SubtitleEmbeddingSession(item: item, task: task)

        #expect(session.missingTranslationCount == 0)
        #expect(session.selectedKind == .bilingual)
        #expect(session.fileName == "Movie.embedded.mp4")
        #expect(session.languageTag == "zh-Hans")

        session.selectedKind = .source
        #expect(session.languageTag == "en")
    }
}
