import Foundation

/// Immutable per-run hints owned by the workflow queue so providers remain stateless across chunks.
public struct TranscriptionRunContext: Equatable, Sendable {
    public let lockedLanguage: String?
    public let splitWindows: Bool

    public static let empty = Self()

    public init(lockedLanguage: String? = nil, splitWindows: Bool = false) {
        self.lockedLanguage = lockedLanguage
        self.splitWindows = splitWindows
    }
}

public protocol TranscriptionProvider: Sendable {
    func transcribe(audio: TranscriptionAudio, context: TranscriptionRunContext) async throws -> TranscriptionEvidence
}

public struct TranscriptionAudio: Sendable {
    public let localURL: URL
    public let sourceStartMilliseconds: Int64
    public let durationMilliseconds: Int64
    public let isSilent: Bool

    public init(localURL: URL, sourceStartMilliseconds: Int64, durationMilliseconds: Int64, isSilent: Bool = false) throws {
        guard localURL.isFileURL, sourceStartMilliseconds >= 0, durationMilliseconds > 0 else {
            throw TranscriptionInputError.invalidAudio
        }
        self.localURL = localURL
        self.sourceStartMilliseconds = sourceStartMilliseconds
        self.durationMilliseconds = durationMilliseconds
        self.isSilent = isSilent
    }
}

/// Raw SDK evidence may have invalid alignment. Conversion to SubtitleCue must validate it explicitly.
public struct RawTranscriptionSegment: Codable, Equatable, Sendable {
    public let startSeconds: Double
    public let endSeconds: Double
    public let text: String
    public let words: [RawWordTiming]?
    public let speaker: String?
    public let averageLogProbability: Double?
    public let noSpeechProbability: Double?
    public let timingSource: TranscriptionTimingSource?

    public init(startSeconds: Double, endSeconds: Double, text: String, words: [RawWordTiming]?,
                speaker: String? = nil, averageLogProbability: Double? = nil,
                noSpeechProbability: Double? = nil, timingSource: TranscriptionTimingSource? = nil) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.text = text
        self.words = words
        self.speaker = speaker?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.averageLogProbability = averageLogProbability
        self.noSpeechProbability = noSpeechProbability
        self.timingSource = timingSource
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        evidenceNumberEqual(lhs.startSeconds, rhs.startSeconds) && evidenceNumberEqual(lhs.endSeconds, rhs.endSeconds) &&
        lhs.text == rhs.text && lhs.words == rhs.words && lhs.speaker == rhs.speaker &&
        evidenceNumberEqual(lhs.averageLogProbability, rhs.averageLogProbability) &&
        evidenceNumberEqual(lhs.noSpeechProbability, rhs.noSpeechProbability) && lhs.timingSource == rhs.timingSource
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

public struct RawWordTiming: Codable, Equatable, Sendable {
    public let text: String
    public let startSeconds: Double
    public let endSeconds: Double
    public let probability: Double?

    public init(text: String, startSeconds: Double, endSeconds: Double, probability: Double?) {
        self.text = text
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.probability = probability
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && evidenceNumberEqual(lhs.startSeconds, rhs.startSeconds) &&
        evidenceNumberEqual(lhs.endSeconds, rhs.endSeconds) && evidenceNumberEqual(lhs.probability, rhs.probability)
    }
}

// Invalid alignment is diagnostic data; an unchanged NaN must not look like a new user edit.
private func evidenceNumberEqual(_ lhs: Double?, _ rhs: Double?) -> Bool {
    lhs == rhs || (lhs?.isNaN == true && rhs?.isNaN == true)
}

public enum TranscriptionInputError: Error { case invalidAudio }

/// Marks provider or configuration errors that invalidate the whole transcription run rather than one chunk.
public protocol TranscriptionBlockingError: Error {
    var blocksTranscription: Bool { get }
}

public enum TranscriptionProgress: Sendable {
    case readingAudio, loadingModel, detectingLanguage
    case uploadingAudio(sentBytes: Int64, totalBytes: Int64)
    case awaitingTranscription
    case retryingAudio(attempt: Int, delaySeconds: Double)
    case decoding(tokenCount: Int)
    case completed(segmentCount: Int)
}

/// Every time in raw evidence is absolute on the source media timeline, including failed alignment.
public struct TranscriptionWindowEvidence: Codable, Equatable, Sendable {
    public let seekFrame: Int
    public let frameCount: Int
    public let decodedText: String
    public let decodedTokens: [Int]
    public let language: String
    public let skippedAsNoSpeech: Bool
    public let segmentsBeforeAlignment: [RawTranscriptionSegment]
    public var alignedSegments: [RawTranscriptionSegment]?
    public var usesSegmentTimings: Bool?

    public init(seekFrame: Int, frameCount: Int, decodedText: String, decodedTokens: [Int], language: String,
                skippedAsNoSpeech: Bool, segmentsBeforeAlignment: [RawTranscriptionSegment],
                alignedSegments: [RawTranscriptionSegment]? = nil, usesSegmentTimings: Bool? = nil) {
        self.seekFrame = seekFrame
        self.frameCount = frameCount
        self.decodedText = decodedText
        self.decodedTokens = decodedTokens
        self.language = language
        self.skippedAsNoSpeech = skippedAsNoSpeech
        self.segmentsBeforeAlignment = segmentsBeforeAlignment
        self.alignedSegments = alignedSegments
        self.usesSegmentTimings = usesSegmentTimings
    }
}

public struct TranscriptionEvidence: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable { case completed, failed, cancelled }
    public let settings: TranscriptionSettings
    public let sourceStartMilliseconds: Int64
    public let durationMilliseconds: Int64
    public var detectedLanguage: String?
    public var windows: [TranscriptionWindowEvidence]
    public var segments: [RawTranscriptionSegment]
    public var partialDecodedText: String?
    public var partialDecodedTokens: [Int]?
    public var cloudResult: CloudTranscriptionResult?
    public var outcome: Outcome
    public var failureReason: String?

    public init(settings: TranscriptionSettings, audio: TranscriptionAudio) {
        self.settings = settings
        sourceStartMilliseconds = audio.sourceStartMilliseconds
        durationMilliseconds = audio.durationMilliseconds
        detectedLanguage = nil
        windows = []
        segments = []
        partialDecodedText = nil
        partialDecodedTokens = nil
        outcome = .failed
    }
}

/// Failure retains unfiltered text and the input range; a partial result is never returned as success.
public struct TranscriptionFailure: Error, LocalizedError, Sendable {
    public let cause: any Error
    public let evidence: TranscriptionEvidence
    public let evidenceURL: URL?
    public let storageError: String?
    public var isCancelled: Bool { evidence.outcome == .cancelled }

    public init(cause: any Error, evidence: TranscriptionEvidence, evidenceURL: URL?, storageError: String? = nil) {
        self.cause = cause
        self.evidence = evidence
        self.evidenceURL = evidenceURL
        self.storageError = storageError
    }

    public var errorDescription: String? {
        let reason = evidence.failureReason ?? String(localized: "转写失败记录缺少原因。", bundle: voxlineLocalizationBundle)
        if let storageError { return String(localized: "\(reason) 原始证据写入失败：\(storageError)", bundle: voxlineLocalizationBundle) }
        return reason
    }
}
