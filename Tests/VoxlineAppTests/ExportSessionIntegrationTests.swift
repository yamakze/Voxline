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
        let session = MediaExportSession(item: item, mediaStore: store)
        let file = try TemporaryExportFile(fileName: session.fileName)
        session.startExport(to: file.url, accessDirectory: file.directory, allowOverwrite: false, temporaryFile: file)
        try #require(session.isExporting)
        shelf.dismiss(session)
        while session.isExporting { try await Task.sleep(for: .milliseconds(10)) }
        #expect(session.errorMessage == nil)
        let retained = try #require(shelf.exports.first)
        #expect(retained === session)
        shelf.reopen(retained)
        let asset = AVURLAsset(url: try #require(session.exportedURL))
        #expect(try await asset.load(.isPlayable))
        #expect(try await !asset.loadTracks(withMediaType: .video).isEmpty)
        #expect(try await !asset.loadTracks(withMediaType: .subtitle).isEmpty)

        #expect(session.previewTime == cue.startMilliseconds)
        session.position = 0.375
        session.video.subtitles = .burnedIn
        session.enhancing = true
        #expect(session.previewTime == 375 && session.previewCueID == cue.id)
        session.enhancing = false
        #expect(session.previewTime == 375)
        session.position = 0.7
        #expect(session.previewCues.isEmpty && session.previewCueID == nil)
        session.previewCueID = cue.id
        #expect(session.previewTime == cue.startMilliseconds)
        session.refreshPreview()
        while session.isPreparing { try await Task.sleep(for: .milliseconds(10)) }
        try #require(session.plan != nil && session.previewImage != nil)
        session.close()
        #expect(session.plan == nil && session.previewImage == nil)
    }

    @Test(.timeLimit(.minutes(1))) func enhancementPreviewAndTrialShareSettingsAndInvalidateTogether() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VoxlineMediaTests/Fixtures/multi-audio.mov")
        let store = LocalMediaStore(directory: root)
        let inspection = try await MediaInspector.shared.inspect(source)
        let identity = try inspection.identity(audioTrackID: #require(inspection.audioTracks.first).id)
        let item = TaskMediaItem(title: "Sample", kind: .video, source: .associated(identity))
        try await store.save(mediaID: item.id, identity: identity, url: source)
        let session = MediaExportSession(item: item, mediaStore: store)
        defer { session.close() }
        #expect(session.video.subtitles == BurnInOptions.EnhancedVideo.Subtitles.none)
        session.refreshPreview()
        while session.isPreparing { try await Task.sleep(for: .milliseconds(10)) }
        try #require(session.errorMessage == nil)
        #expect(session.previewImage != nil && session.originalImage != nil)
        session.renderSample()
        while session.isPreparing { try await Task.sleep(for: .milliseconds(10)) }
        try #require(session.errorMessage == nil)
        let url = try #require(session.sample?.file.url)
        #expect(try await AVURLAsset(url: url).load(.isPlayable))
        session.renderSample()
        #expect(!session.isPreparing && session.sample?.file.url == url)
        let original = try #require(session.originalImage)
        session.video.settings.sharpness = 0.7
        #expect(session.sample == nil && session.plan == nil && session.previewImage == nil && session.originalImage === original)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        session.refreshPreview()
        while session.isPreparing { try await Task.sleep(for: .milliseconds(10)) }
        try #require(session.originalImage === original && session.previewImage != nil)
        let file = try TemporaryExportFile(fileName: session.fileName)
        session.startExport(to: file.url, accessDirectory: file.directory, allowOverwrite: false, temporaryFile: file)
        while session.isExporting { try await Task.sleep(for: .milliseconds(10)) }
        #expect(session.errorMessage == nil && session.exportedURL == file.url)
        #expect(session.plan == nil && session.previewImage == nil && session.originalImage == nil)
        session.position = 0.25
        session.refreshPreview()
        while session.isPreparing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(session.previewImage != nil && session.temporaryExport === file && session.exportedURL == file.url)
    }

    @Test(.timeLimit(.minutes(1))) func minimizedExportRetainsItsSessionAndFailureUntilReopened() async throws {
        let shelf = VideoExportShelf()
        let cue = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 500, sourceText: "Caption")
        let item = TaskMediaItem(title: "Missing source", kind: .video, source: .unassociated, cues: [cue])
        let session = MediaExportSession(item: item, parameters: nil)
        let file = try TemporaryExportFile(fileName: session.fileName)
        session.startExport(to: file.url, accessDirectory: file.directory, allowOverwrite: false, temporaryFile: file)
        shelf.minimize(session)
        shelf.dismiss(session)
        while session.isExporting { try await Task.sleep(for: .milliseconds(10)) }
        #expect(shelf.exports.count == 1)
        let retained = try #require(shelf.exports.first)
        #expect(retained === session)
        #expect(retained.errorMessage == SubtitleEmbeddingError.missingMedia.localizedDescription)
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
        let translatedSession = MediaExportSession(item: translatedItem)
        #expect(translatedSession.kind == .bilingual)
        #expect(translatedSession.previewCueID == translatedCue.id)
        #expect(translatedSession.passthrough)
        translatedSession.kind = .translation
        translatedSession.video.subtitles = .burnedIn
        translatedSession.fontSize = 48
        translatedSession.enhancing = true
        translatedSession.video.settings.sharpness = 0.7
        translatedSession.enhancing = false
        #expect(translatedSession.video.subtitles == .burnedIn)
        #expect(translatedSession.kind == .translation && translatedSession.fontSize == 48)
        #expect(translatedSession.video.settings.sharpness == 0.7)
        #expect(translatedSession.fileName == "Sample.subtitled.mp4")

        translatedSession.exportedURL = URL(fileURLWithPath: "/tmp/stale.mp4")
        translatedSession.errorMessage = "stale"
        translatedSession.codec = .hevc
        #expect(translatedSession.exportedURL == nil)
        #expect(translatedSession.errorMessage == nil)

        let untranslatedCue = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 1000, sourceText: "Only source")
        let sourceItem = TaskMediaItem(title: "Clip", kind: .video, source: .unassociated, cues: [untranslatedCue])
        let sourceSession = MediaExportSession(item: sourceItem)
        #expect(sourceSession.kind == .source)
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
        let session = MediaExportSession(item: item, parameters: task.parameters)

        #expect(session.missingTranslationCount == 0)
        #expect(session.kind == .bilingual)
        #expect(session.fileName == "Movie.embedded.mp4")
        #expect(session.languageTag == "zh-Hans")

        session.kind = .source
        #expect(session.languageTag == "en")
    }
}
