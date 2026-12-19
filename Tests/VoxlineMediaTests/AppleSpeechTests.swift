import Foundation
import Testing
import VoxlineCore
@testable import VoxlineMedia

struct AppleSpeechTests {
    @Test func timestampsUseSourceTimelineAndUntimedPunctuationSurvives() throws {
        let settings = TranscriptionSettings(provider: .appleSpeech, modelID: TranscriptionSettings.appleSpeechModelID,
                                             languageMode: .specified, languageCode: "en-US")
        let audio = try TranscriptionAudio(localURL: URL(fileURLWithPath: "/tmp/chunk.wav"),
                                           sourceStartMilliseconds: 30_000, durationMilliseconds: 4000)
        var evidence = TranscriptionEvidence(settings: settings, audio: audio)
        evidence.appendSpeechResult(text: "First", start: 0, end: 2, words: [
            .init(text: "First", startSeconds: 0.25, endSeconds: 1.75, probability: 0.9)])
        evidence.appendSpeechResult(text: "Next!", start: 2, end: 4, words: [
            .init(text: "Next", startSeconds: 2, endSeconds: 3.8, probability: 0.8)])
        evidence.outcome = .completed
        let result = try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: 34_000)
        #expect(result.entries.map(\.alignment) == [.words, .segment])
        #expect(result.cues.map(\.startMilliseconds) == [30_250, 32_000])
        #expect(result.cues.map(\.endMilliseconds) == [31_750, 34_000])
        #expect(result.cues.map(\.sourceText) == ["First", "Next!"])
    }
}
