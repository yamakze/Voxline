import Foundation
import Testing
import VoxlineCore
import VoxlineMedia
@testable import VoxlineApp

@Suite("Export session integration", .serialized) @MainActor
struct ExportSessionIntegrationTests {
    @Test func minimizedExportRetainsItsSessionAndFailureUntilReopened() async throws {
        let shelf = VideoExportShelf()
        let item = TaskMediaItem(title: "Missing source", kind: .video, source: .unassociated)
        let session = SubtitleEmbeddingSession(item: item, task: nil)
        let file = try TemporaryExportFile(fileName: session.fileName)
        session.startExport(to: file.url, accessDirectory: file.directory, allowOverwrite: false, temporaryFile: file)
        shelf.minimize(.embedding(session))
        shelf.dismiss(.embedding(session))
        while session.isExporting { await Task.yield() }
        #expect(shelf.exports.count == 1)
        let retained = try #require(shelf.exports.first)
        #expect(retained.session === session)
        #expect(retained.session.errorMessage != nil)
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

        translatedSession.close()
        #expect(translatedSession.plan == nil)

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
