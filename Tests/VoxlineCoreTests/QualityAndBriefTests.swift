import Foundation
import Testing
@testable import VoxlineCore

@Suite("Translation quality inspection, brief lifecycle, speaker and prompt validation")
struct QualityAndBriefTests {
    @Test func qualityInspectorFlagsDensityGlossaryUntranslatedAndMalformedOutputs() throws {
        let brief = TranslationBrief(
            synopsis: "AI compiler engineering talk.",
            styleNotes: "Concise Simplified Chinese.",
            glossary: [
                .init(source: "AI", target: "人工智能"),
                .init(source: "Voxline", target: "Voxline"),
                .init(source: "大模型", target: "Large Model")
            ]
        )

        var dense = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 1000, sourceText: "Short source.")
        dense.translation = .succeeded(text: String(repeating: "译", count: 20), sourceRevision: 1) // 40 cols/s > 34
        let denseIssues = SubtitleQualityInspector(glossary: brief.glossary).inspect(dense)
        #expect(denseIssues.contains { if case .highReadingSpeed = $0 { return true }; return false })

        // ASCII glossary matching must respect word boundaries: "wait" and "air" must not trigger "AI".
        var safeBoundary = try SubtitleCue(id: UUID(), startMilliseconds: 1000, endMilliseconds: 3000, sourceText: "Please wait in fresh air.")
        safeBoundary.translation = .succeeded(text: "请在户外稍等。", sourceRevision: 1)
        #expect(SubtitleQualityInspector(glossary: brief.glossary).inspect(safeBoundary).isEmpty)

        var missedASCII = try SubtitleCue(id: UUID(), startMilliseconds: 3000, endMilliseconds: 5000, sourceText: "Use AI to build Voxline.")
        missedASCII.translation = .succeeded(text: "用机器智能构建 Voxline。", sourceRevision: 1)
        #expect(SubtitleQualityInspector(glossary: brief.glossary).inspect(missedASCII) == [
            .missingGlossaryTerm(source: "AI", expected: "人工智能")
        ])

        var missedCJK = try SubtitleCue(id: UUID(), startMilliseconds: 5000, endMilliseconds: 7000, sourceText: "运行大模型推理。")
        missedCJK.translation = .succeeded(text: "Run neural inference.", sourceRevision: 1)
        #expect(SubtitleQualityInspector(glossary: brief.glossary).inspect(missedCJK) == [
            .missingGlossaryTerm(source: "大模型", expected: "Large Model")
        ])

        var untranslated = try SubtitleCue(id: UUID(), startMilliseconds: 7000, endMilliseconds: 9000, sourceText: "Hello world.")
        untranslated.translation = .succeeded(text: "hello world.", sourceRevision: 1)
        #expect(SubtitleQualityInspector(glossary: []).inspect(untranslated) == [.untranslated])

        // Short interjections or numbers (< 4 letters) must not false-positive as untranslated.
        var okCue = try SubtitleCue(id: UUID(), startMilliseconds: 9000, endMilliseconds: 10000, sourceText: "OK!")
        okCue.translation = .succeeded(text: "OK!", sourceRevision: 1)
        #expect(SubtitleQualityInspector(glossary: []).inspect(okCue).isEmpty)

        var malformed = try SubtitleCue(id: UUID(), startMilliseconds: 10000, endMilliseconds: 12000, sourceText: "Next line.")
        malformed.translation = .succeeded(text: "<think>reason</think>下一句。", sourceRevision: 1)
        #expect(SubtitleQualityInspector(glossary: []).inspect(malformed) == [.malformedOutput])
    }

    @Test func recognizesNumberChangesAndRepeatedLinesButPreservesLiteralTerms() throws {
        let inspector = SubtitleQualityInspector(glossary: [.init(source: "Xcode", target: "Xcode")], targetLanguage: "zh")
        var cue = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 2000, sourceText: "Growth: 25%")
        cue.translation = .succeeded(text: "增长率为 25％", sourceRevision: 1)
        #expect(inspector.inspect(cue).isEmpty)
        cue.translation = .succeeded(text: "预计增长率为 50%", sourceRevision: 1)
        #expect(inspector.inspect(cue) == [.missingNumber])
        var next = try SubtitleCue(id: UUID(), startMilliseconds: 2000, endMilliseconds: 4000, sourceText: "Then a decline.")
        next.translation = cue.translation
        #expect(inspector.inspect(next, previous: cue) == [.repeatedLine])
        var brand = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 2000, sourceText: "Xcode")
        brand.translation = .succeeded(text: "Xcode", sourceRevision: 1)
        #expect(inspector.inspect(brand).isEmpty)

        // Fullwidth digits/punctuation, thousands grouping, space before %, and non-thousands commas.
        let pairs: [(String, String, Bool)] = [
            ("Total 1,234,567.5 %", "总计 １，２３４，５６７．５　％", true),
            ("Rate 15 % and 3.14", "比率 15% 以及 3.14", true),
            ("Codes 1,23 and 1,2345", "编号 1 和 23 以及 1 和 2345", true),
            ("Total 1,234,567", "总计 123456", false),
            ("Rate 15  %", "比率 15", true),
            ("Rate 15  %", "比率 15%", false)
        ]
        for (source, translation, expectedClean) in pairs {
            var c = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 10_000, sourceText: source)
            c.translation = .succeeded(text: translation, sourceRevision: 1)
            let issues = inspector.inspect(c)
            #expect(issues.contains(.missingNumber) == !expectedClean)
        }
    }

    @Test func speakerPropagatesThroughSegmenterSplitMergeAndDocumentRoundTrip() throws {
        let media = try MediaIdentity(fileName: "interview.wav", byteCount: 256,
            fingerprint: String(repeating: "a", count: 64), durationMilliseconds: 10_000, audioTrackID: 1)
        let settings = TranscriptionSettings(provider: .openAICompatible, modelID: "nova-3",
            cloud: .init(serviceID: UUID(), baseURL: URL(string: "https://asr.example/v1")!, protocolKind: .deepgram))
        let audio = try TranscriptionAudio(localURL: URL(fileURLWithPath: "/unused.wav"),
            sourceStartMilliseconds: 0, durationMilliseconds: 6_000)
        var evidence = TranscriptionEvidence(settings: settings, audio: audio)
        evidence.cloudResult = .init(text: "First speaker. Second speaker.", segments: [
            .init(start: 0.2, end: 2.2, text: "First speaker.", speaker: "Speaker 1"),
            .init(start: 2.5, end: 4.5, text: "Second speaker.", speaker: "Speaker 2")
        ], timingSource: .service)
        let completed = try CloudTranscriptionAlignment.completedEvidence(from: evidence)
        let segmented = try SubtitleSegmenter.segment(completed, sourceID: UUID(), mediaDurationMilliseconds: 10_000)
        #expect(segmented.cues.map(\.speaker) == ["chunk-0:Speaker 1", "chunk-0:Speaker 2"])

        var item = TaskMediaItem(title: "Interview", kind: .audio, source: .associated(media), cues: segmented.cues)
        let first = item.cues[0]
        try item.splitSubtitle(comparedTo: first, atMilliseconds: 1200,
            firstSourceText: "First", secondSourceText: "speaker.", firstTranslationText: "", secondTranslationText: "")
        #expect(item.cues.prefix(2).map(\.speaker) == ["chunk-0:Speaker 1", "chunk-0:Speaker 1"])

        // Merging two cues with the same speaker preserves it.
        try item.mergeSubtitles(comparedTo: Array(item.cues.prefix(2)), sourceText: "First speaker.", translationText: "")
        #expect(item.cues.map(\.speaker) == ["chunk-0:Speaker 1", "chunk-0:Speaker 2"])

        // Merging two cues with distinct speakers clears the ambiguous speaker label.
        try item.mergeSubtitles(comparedTo: item.cues, sourceText: "First speaker. Second speaker.", translationText: "")
        #expect(item.cues.map(\.speaker) == [nil])

        var blankSpeaker = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 500, sourceText: "Hi")
        blankSpeaker.speaker = "   "
        #expect(throws: DomainValidationError.invalidCue(blankSpeaker.id)) {
            try blankSpeaker.validate()
        }
    }

    @Test func promptAndBriefValidationAndTargetLanguageResetWorkAtomically() throws {
        // Prompt validation and Apple Speech restriction.
        let validPrompt = TranscriptionSettings(modelID: "openai_whisper-base", prompt: "  Voxline, WhisperKit  ")
        #expect(validPrompt.prompt == "Voxline, WhisperKit")
        try validPrompt.validate()

        let oversizedPrompt = TranscriptionSettings(modelID: "openai_whisper-base", prompt: String(repeating: "a", count: 1_001))
        #expect(throws: DomainValidationError.invalidTranscriptionPrompt) { try oversizedPrompt.validate() }

        let applePrompt = TranscriptionSettings(provider: .appleSpeech, modelID: TranscriptionSettings.appleSpeechModelID,
            languageMode: .specified, languageCode: "en-US", prompt: "Terms")
        #expect(throws: DomainValidationError.invalidAppleSpeechSettings) { try applePrompt.validate() }

        // Brief validation bounds.
        #expect(throws: DomainValidationError.invalidTranslationBrief) {
            try TranslationBrief(synopsis: String(repeating: "x", count: 2_001)).validate()
        }
        #expect(throws: DomainValidationError.invalidTranslationBrief) {
            try TranslationBrief(synopsis: "Ok", styleNotes: String(repeating: "y", count: 1_001)).validate()
        }
        #expect(throws: DomainValidationError.invalidTranslationBrief) {
            let entries = (0..<41).map { TranslationGlossaryEntry(source: "S\($0)", target: "T\($0)") }
            try TranslationBrief(synopsis: "Ok", glossary: entries).validate()
        }
        #expect(throws: DomainValidationError.invalidTranslationBrief) {
            try TranslationBrief(synopsis: "Ok", glossary: [.init(source: "", target: "T")]).validate()
        }

        // Brief persistence and clearing when switching target language.
        let media = try MediaIdentity(fileName: "talk.wav", byteCount: 64,
            fingerprint: String(repeating: "b", count: 64), durationMilliseconds: 4_000, audioTrackID: 1)
        let zh = try TranslationSettings(baseURL: URL(string: "https://api.example/v1")!,
            modelID: "gpt-4o", targetLanguage: "zh-Hans", serviceID: UUID(), enableContextBrief: true)
        var item = TaskMediaItem(title: "Talk", kind: .audio, source: .associated(media))
        let brief = TranslationBrief(synopsis: "Swift concurrency overview", styleNotes: "Technical",
                                     glossary: [.init(source: "actor", target: "执行体")])
        item.translationBrief = brief
        var task = ProcessingTask(items: [item], parameters: .init(transcription: .whisperKitBaseline, translation: zh))
        try task.recordStart()
        let reopened = try TaskDocumentCodec.decode(TaskDocumentCodec.encode(task))
        #expect(reopened.formatVersion == ProcessingTask.currentFormatVersion)
        #expect(reopened.items[0].translationBrief == brief)

        var nextParams = reopened.parameters
        nextParams.translation = try TranslationSettings(baseURL: URL(string: "https://api.example/v1")!,
            modelID: "gpt-4o", targetLanguage: "ja", serviceID: UUID())
        var mutated = reopened
        try mutated.updateParameters(nextParams, discardingTranslations: true)
        #expect(mutated.items[0].translationBrief == nil)
    }

    @Test func frozenTermsOverrideGeneratedTermsAndSurviveSourceReplacement() throws {
        let terms = [TranslationGlossaryEntry(source: "Xcode", target: "Xcode")]
        let translation = try TranslationSettings(baseURL: URL(string: "https://test.example")!,
            modelID: "model", targetLanguage: "zh", enableContextBrief: true, commonGlossary: terms)
        let generated = TranslationBrief(synopsis: "Original", glossary: [
            .init(source: "xcode", target: "wrong"), .init(source: "API", target: "接口")
        ])
        let media = try MediaIdentity(fileName: "speech.wav", byteCount: 64,
            fingerprint: String(repeating: "a", count: 64), durationMilliseconds: 5000, audioTrackID: 1)
        let item = TaskMediaItem(title: "Media", kind: .audio, source: .associated(media))
        var task = ProcessingTask(items: [item], parameters: .init(transcription: .whisperKitBaseline, translation: translation))
        let entries = [SubtitleImportEntry(startMilliseconds: 0, endMilliseconds: 2000, text: "Xcode")]
        try task.importOriginalSubtitles(mediaID: item.id, entries: entries, origin: .file(name: "a"), comparedTo: item)
        task.items[0].translationBrief = translation.initialBrief(generated: generated)
        let snapshot = task.items[0]
        #expect(snapshot.effectiveBrief?.glossary.map(\.target) == ["Xcode", "接口"])
        try task.importOriginalSubtitles(mediaID: item.id, entries: entries, origin: .file(name: "b"),
                                         comparedTo: snapshot, replacingExisting: true)
        let opened = try TaskDocumentCodec.decode(TaskDocumentCodec.encode(task))
        #expect(opened.items[0].needsContextBrief)
        #expect(opened.items[0].effectiveBrief == TranslationBrief(glossary: terms))
    }

    @Test func polishCheckpointModeSurvivesSplitAndSerialization() throws {
        let media = try MediaIdentity(fileName: "sample.wav", byteCount: 64,
            fingerprint: String(repeating: "c", count: 64), durationMilliseconds: 6_000, audioTrackID: 1)
        let translation = try TranslationSettings(baseURL: URL(string: "https://api.example/v1")!,
            modelID: "model", targetLanguage: "zh-Hans", serviceID: UUID())
        let entries = (0..<4).map { idx in
            SubtitleImportEntry(startMilliseconds: Int64(idx * 1000), endMilliseconds: Int64(idx * 1000 + 900),
                                text: "Line \(idx)")
        }
        let item = TaskMediaItem(title: "Sample", kind: .audio, source: .associated(media))
        var task = ProcessingTask(items: [item],
                                  parameters: .init(transcription: .whisperKitBaseline, translation: translation))
        try task.importOriginalSubtitles(mediaID: item.id, entries: entries, origin: .file(name: "sample.srt"), comparedTo: item)
        for index in task.items[0].cues.indices {
            task.items[0].cues[index].translation = .succeeded(text: "初稿 \(index)", sourceRevision: 1)
        }
        let cues = task.items[0].cues

        let batchIDs = try task.items[0].prepareTranslationBatches(mode: .polish) { _ in [cues.map(\.id)] }
        let batchID = try #require(batchIDs.first)
        #expect(task.items[0].checkpoint?.translationBatches.first?.mode == .polish)
        try task.items[0].beginTranslationBatch(batchID)
        let children = try task.items[0].splitTranslationBatch(batchID)
        #expect(children.count == 2)
        let reopened = try TaskDocumentCodec.decode(TaskDocumentCodec.encode(task))
        let childModes = reopened.items[0].checkpoint?.translationBatches.filter { children.contains($0.id) }.map(\.mode)
        #expect(childModes == [.polish, .polish])
        try task.items[0].beginTranslationBatch(children[0])
        try task.items[0].commitTranslationBatch(children[0], outputs: cues.prefix(2).map { .init(cueID: $0.id, text: "润色") })
        let partial = try TaskDocumentCodec.decode(TaskDocumentCodec.encode(task)).items[0]
        #expect(partial.canResumeProcessing)
        #expect(partial.checkpoint?.translationBatches.map(\.isCompleted) == [true, false])
    }
}
