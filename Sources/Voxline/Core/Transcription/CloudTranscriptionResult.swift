import Foundation

public enum TranscriptionTimingSource: String, Codable, Sendable {
    case service, modelGenerated, audioRange
}

/// Recognition survives alignment failure; relative times retain their actual provenance.
public struct CloudTranscriptionResult: Codable, Equatable, Sendable {
    public let text: String
    public let segments: [Segment]?
    public let timingSource: TranscriptionTimingSource

    public struct Word: Codable, Equatable, Sendable {
        public let text: String
        public let start: Double
        public let end: Double
        public let probability: Double?

        public init(text: String, start: Double, end: Double, probability: Double? = nil) {
            self.text = text
            self.start = start
            self.end = end
            self.probability = probability
        }
    }

    public struct Segment: Codable, Equatable, Sendable {
        public let start: Double
        public let end: Double
        public let text: String
        public let words: [Word]?
        public let speaker: String?
        public let averageLogProbability: Double?
        public let noSpeechProbability: Double?

        public init(start: Double, end: Double, text: String, words: [Word]? = nil, speaker: String? = nil,
                    averageLogProbability: Double? = nil, noSpeechProbability: Double? = nil) {
            self.start = start
            self.end = end
            self.text = text
            self.words = words
            self.speaker = speaker
            self.averageLogProbability = averageLogProbability
            self.noSpeechProbability = noSpeechProbability
        }
    }

    public init(text: String, segments: [Segment]?, timingSource: TranscriptionTimingSource) {
        self.text = text
        self.segments = segments
        self.timingSource = timingSource
    }
}

public enum CloudTranscriptionAlignment {
    /// Re-attaches punctuation and spacing from `segmentText` onto word timings so text stays 100% lossless.
    public static func alignWords(_ words: [CloudTranscriptionResult.Word], to segmentText: String) -> [CloudTranscriptionResult.Word]? {
        guard !words.isEmpty else { return nil }
        var aligned: [CloudTranscriptionResult.Word] = []
        aligned.reserveCapacity(words.count)
        var searchStart = segmentText.startIndex
        for word in words {
            let token = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            guard let range = segmentText.range(of: token, options: [.caseInsensitive], range: searchStart..<segmentText.endIndex) else {
                return nil
            }
            var start = searchStart
            // Attach trailing punctuation to the previous word, keeping whitespace with the next.
            if !aligned.isEmpty, start < range.lowerBound, !segmentText[start].isWhitespace {
                let prefix = segmentText[start..<range.lowerBound]
                start = prefix.firstIndex(where: \.isWhitespace) ?? range.lowerBound
                let previous = aligned[aligned.count - 1]
                aligned[aligned.count - 1] = .init(text: previous.text + segmentText[searchStart..<start],
                    start: previous.start, end: previous.end, probability: previous.probability)
            }
            aligned.append(.init(text: String(segmentText[start..<range.upperBound]),
                                 start: word.start, end: word.end, probability: word.probability))
            searchStart = range.upperBound
        }
        guard !aligned.isEmpty else { return nil }
        if searchStart < segmentText.endIndex {
            let tail = String(segmentText[searchStart..<segmentText.endIndex])
            let last = aligned[aligned.count - 1]
            aligned[aligned.count - 1] = .init(text: last.text + tail, start: last.start, end: last.end, probability: last.probability)
        }
        return aligned
    }

    public static func completedEvidence(from original: TranscriptionEvidence) throws -> TranscriptionEvidence {
        guard let result = original.cloudResult else { throw CloudTranscriptionError.invalidResponse }
        var evidence = original
        let (rangeEnd, overflow) = evidence.sourceStartMilliseconds.addingReportingOverflow(evidence.durationMilliseconds)
        guard !overflow, evidence.sourceStartMilliseconds >= 0, evidence.durationMilliseconds > 0 else {
            throw TranscriptionInputError.invalidAudio
        }
        let offset = Double(evidence.sourceStartMilliseconds) / 1000
        let durationSeconds = Double(evidence.durationMilliseconds) / 1000
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let audioRangeSegments: [RawTranscriptionSegment] = text.isEmpty ? [] : [.init(
            startSeconds: offset, endSeconds: Double(rangeEnd) / 1000,
            text: text, words: nil, timingSource: .audioRange)]
        if let segments = result.segments {
            // Punctuation can carry meaning (1.5 vs 15, -3 vs 3). Advisory text cannot replace it.
            let matchesTranscript = segments.lazy.flatMap(\.text).filter { !$0.isWhitespace }
                .elementsEqual(text.lazy.filter { !$0.isWhitespace }) && (text.isEmpty || !segments.isEmpty)
            guard matchesTranscript || (result.timingSource == .modelGenerated && !text.isEmpty) else {
                throw CloudTranscriptionError.invalidResponse
            }
            // Model annotations are advisory: keep the full transcript if their words disagree.
            evidence.segments = matchesTranscript ? segments.map { segment in
                let mappedWords = validatedWords(segment.words, matching: segment.text, offset: offset,
                                                 lower: offset, upper: offset + durationSeconds)
                return .init(startSeconds: offset + segment.start, endSeconds: offset + segment.end,
                             text: segment.text, words: mappedWords, speaker: segment.speaker,
                             averageLogProbability: segment.averageLogProbability,
                             noSpeechProbability: segment.noSpeechProbability, timingSource: result.timingSource)
            } : audioRangeSegments
        } else {
            guard result.timingSource != .service else { throw CloudTranscriptionError.invalidResponse }
            evidence.segments = audioRangeSegments
        }
        evidence.partialDecodedText = nil
        evidence.partialDecodedTokens = nil
        evidence.failureReason = nil
        evidence.outcome = .completed
        // Validate before publishing and before a retry can replace any committed cues.
        do {
            _ = try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: rangeEnd)
        } catch let error as SubtitleSegmentationError where result.timingSource == .modelGenerated && !text.isEmpty {
            switch error {
            case .invalidSegment, .invalidCueTiming:
                // Generated timing cannot invalidate a complete short-audio transcript.
                // cloudResult retains the original annotations for diagnosis and retry.
                evidence.segments = audioRangeSegments
                _ = try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: rangeEnd)
            default: throw error
            }
        } catch let error as SubtitleSegmentationError where result.timingSource == .service && evidence.segments.contains(where: { $0.words != nil }) {
            // If service-level word timings overlap or drift slightly across adjacent segments, retain valid segment timings.
            if case .invalidWords = error {
                evidence.segments = evidence.segments.map {
                    .init(startSeconds: $0.startSeconds, endSeconds: $0.endSeconds, text: $0.text, words: nil,
                          speaker: $0.speaker, averageLogProbability: $0.averageLogProbability,
                          noSpeechProbability: $0.noSpeechProbability, timingSource: $0.timingSource)
                }
                _ = try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: rangeEnd)
            } else {
                throw error
            }
        }
        return evidence
    }

    private static func validatedWords(_ words: [CloudTranscriptionResult.Word]?, matching segmentText: String,
                                       offset: Double, lower: Double, upper: Double) -> [RawWordTiming]? {
        guard let words, !words.isEmpty else { return nil }
        let wordText = words.map(\.text).joined().precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace }
        let expectedText = segmentText.precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace }
        guard wordText == expectedText else { return nil }
        var previousEnd = lower - 0.05
        var result: [RawWordTiming] = []
        result.reserveCapacity(words.count)
        for word in words {
            let start = offset + word.start
            let end = offset + word.end
            let probability = word.probability ?? 1.0
            guard start.isFinite, end.isFinite, probability.isFinite, (0...1).contains(probability),
                  start >= lower - 0.05, end <= upper + 0.05, end >= start, start >= previousEnd - 0.05 else {
                return nil
            }
            let clampedStart = max(lower, previousEnd, start)
            let clampedEnd = min(upper, max(clampedStart, end))
            previousEnd = clampedEnd
            result.append(RawWordTiming(text: word.text, startSeconds: clampedStart, endSeconds: clampedEnd, probability: probability))
        }
        return result
    }
}
