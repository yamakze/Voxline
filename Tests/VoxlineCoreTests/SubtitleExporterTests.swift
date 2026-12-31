import Foundation
import Testing
@testable import VoxlineCore

@Suite("Strict SRT export")
struct SubtitleExporterTests {
    @Test func standaloneFormatsPreserveAbsoluteTimeAndEscapeWebVTT() throws {
        let sample = try SubtitleCue(id: UUID(), startMilliseconds: 65001, endMilliseconds: 67000, sourceText: "<A> & B")
        let vtt = try SubtitleExporter.generate(cues: [sample], kind: .source, format: .vtt)
        #expect(vtt == "WEBVTT\n\n00:01:05.001 --> 00:01:07.000\n&lt;A&gt; &amp; B\n\n")
        #expect(try SubtitleExporter.generate(cues: [sample], kind: .source, format: .txt) == "<A> & B\n")
        #expect(try SubtitleExporter.generate(cues: [sample], kind: .source, format: .md).contains("**00:01:05.001**"))
        for format in SubtitleFormat.allCases {
            #expect(throws: SubtitleExportError.incompleteTranslations(1)) {
                try SubtitleExporter.generate(cues: [sample], kind: .translation, format: format)
            }
        }
    }

    @Test func batchPreservesExistingFilesAndStopsAfterCommittedOutput() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let existing = folder.appending(path: "Clip.source.md")
        try Data("original".utf8).write(to: existing)
        let cue = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 500, sourceText: "# title\n![link](url)")
        let item = TaskMediaItem(title: "Clip.mp4", kind: .video, source: .unassociated, cues: [cue])
        let operation = Task {
            try await SubtitleExporter.export(items: [item, item, item], kind: .source, format: .md, into: folder) { count in
                if count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(try String(contentsOf: existing, encoding: .utf8) == "original")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 3)
        let text = try String(contentsOf: folder.appending(path: "Clip.source (3).md"), encoding: .utf8)
        #expect(text.contains("\n    # title\n    ![link](url)"))
    }

    @Test func lastCueCodecRoundingClampsAtExportWithoutMutatingTheEditedCue() throws {
        let media = try MediaIdentity(fileName: "clip.mp4", byteCount: 10, fingerprint: String(repeating: "a", count: 64),
                                      durationMilliseconds: 1000, audioTrackID: 1)
        let last = try cue(start: 500, end: 1100)
        let result = try SubtitleExporter.generate(cues: [last], kind: .bilingual, media: media)
        #expect(result.contains("00:00:00,500 --> 00:00:01,000"))
        #expect(last.endMilliseconds == 1100)
        #expect(result.contains("你好。"))
    }
    private func cue(start: Int64 = 3_600_001, end: Int64 = 3_602_999) throws -> SubtitleCue {
        var cue = try SubtitleCue(id: UUID(), startMilliseconds: start, endMilliseconds: end,
                                  sourceText: "Hello.\r\n\r\nWorld!")
        cue.translation = .succeeded(text: "你好。\n\n世界！", sourceRevision: 1)
        return cue
    }

    @Test func threeKindsKeepRecordsTimesAndBilingualOrder() throws {
        let cues = try [cue(), cue(start: 3_603_000, end: 3_604_000)]
        let source = try SubtitleExporter.generate(cues: cues, kind: .source)
        #expect(source == "1\n01:00:00,001 --> 01:00:02,999\nHello.\nWorld!\n\n2\n01:00:03,000 --> 01:00:04,000\nHello.\nWorld!\n")
        let translated = try SubtitleExporter.generate(cues: cues, kind: .translation)
        #expect(translated.contains("你好。\n世界！\n\n2\n"))
        #expect(!translated.contains("Hello"))
        let bilingual = try SubtitleExporter.generate(cues: cues, kind: .bilingual)
        #expect(bilingual.contains("Hello.\nWorld!\n你好。\n世界！\n\n2\n"))
        #expect(!bilingual.contains("\r"))
        #expect(SubtitleExporter.formatSRTTimestamp(milliseconds: 3_600_000_001) == "1000:00:00,001")
        #expect(SubtitleExporter.suggestedFileName(mediaTitle: "中文.audio.wav", kind: .source) == "中文.audio.source.srt")
    }

    @Test(arguments: [SRTOutputKind.translation, .bilingual])
    func missingTranslationRejectsWholeExportAndEditingSourceRetainsTranslation(kind: SRTOutputKind) throws {
        let valid = try cue(start: 0, end: 1000)
        var missing = try cue(start: 1000, end: 2000)
        missing.translation = .pending
        #expect(throws: SubtitleExportError.incompleteTranslations(1)) {
            try SubtitleExporter.generate(cues: [valid, missing], kind: kind)
        }
        missing.translation = .failed(reason: "Service unavailable")
        #expect(throws: SubtitleExportError.incompleteTranslations(1)) {
            try SubtitleExporter.generate(cues: [valid, missing], kind: kind)
        }
        missing.translation = .succeeded(text: "人工译文", sourceRevision: 1)
        try missing.replaceSourceText(with: "Edited source")
        #expect(try SubtitleExporter.generate(cues: [valid, missing], kind: kind).contains("人工译文"))
        #expect(try SubtitleExporter.generate(cues: [valid, missing], kind: .source).contains("Edited source"))
    }

    @Test func invalidTimelineOrMediaBoundaryCannotBeSerialized() throws {
        #expect(throws: SubtitleExportError.emptyCues) { try SubtitleExporter.generate(cues: [], kind: .source) }
        var invalid = try cue(start: 0, end: 1000)
        invalid.startMilliseconds = -1
        #expect(throws: (any Error).self) { try SubtitleExporter.generate(cues: [invalid], kind: .source) }
        let first = try cue(start: 0, end: 1000), overlapping = try cue(start: 500, end: 1500)
        #expect(try SubtitleExporter.generate(cues: [first, overlapping], kind: .bilingual).contains("00:00:00,500 --> 00:00:01,500"))
        #expect(throws: (any Error).self) { try SubtitleExporter.generate(cues: [first, first], kind: .source) }
        let media = try MediaIdentity(fileName: "clip.mp4", byteCount: 1, fingerprint: String(repeating: "a", count: 64), durationMilliseconds: 500, audioTrackID: 1)
        #expect(try SubtitleExporter.generate(cues: [first], kind: .source, media: media).contains("00:00:00,000 --> 00:00:00,500"))
        let outside = try cue(start: 500, end: 1000)
        #expect(throws: (any Error).self) { try SubtitleExporter.generate(cues: [outside], kind: .source, media: media) }
    }

    @Test func atomicUTF8WriteRequiresOverwriteChoiceAndPreservesFileOnValidationFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("中文.bilingual.srt")
        let original = Data("existing subtitles".utf8)
        try original.write(to: url)
        let valid = try cue()
        await #expect(throws: SubtitleExportError.fileAlreadyExists) {
            try await SubtitleExporter.export(cues: [valid], kind: .bilingual, to: url)
        }
        #expect(try Data(contentsOf: url) == original)
        var invalid = valid
        invalid.translation = .pending
        await #expect(throws: SubtitleExportError.incompleteTranslations(1)) {
            try await SubtitleExporter.export(cues: [invalid], kind: .translation, to: url, allowOverwrite: true)
        }
        #expect(try Data(contentsOf: url) == original)
        try await SubtitleExporter.export(cues: [valid], kind: .bilingual, to: url, allowOverwrite: true)
        #expect(try Data(contentsOf: url) == Data(SubtitleExporter.generate(cues: [valid], kind: .bilingual).utf8))
        let blocked = directory.appendingPathComponent("blocked")
        try Data("occupied".utf8).write(to: blocked)
        do {
            try await SubtitleExporter.export(cues: [valid], kind: .source, to: blocked.appendingPathComponent("file.srt"))
            Issue.record("Expected explicit write failure")
        } catch SubtitleExportError.writeFailed(let reason) { #expect(!reason.isEmpty) }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await SubtitleExporter.export(cues: [valid], kind: .source, to: url, allowOverwrite: true)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try Data(contentsOf: url) == Data(SubtitleExporter.generate(cues: [valid], kind: .bilingual).utf8))
    }

    @Test(arguments: ["", ".srt", "../clip.srt", "folder/clip.srt", "folder\\clip.srt", "clip.txt", "clip\0.srt"])
    func invalidFileNameCannotEscapeChosenDirectory(name: String) {
        #expect(throws: SubtitleExportError.invalidFileName) { try SubtitleExporter.validateFileName(name) }
    }
}
