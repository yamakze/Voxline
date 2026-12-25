import Foundation
import VoxlineCore

/// Audio Transcriptions protocol supporting verbose_json (word + segment timestamps).
public struct OpenAITranscriptionProvider: TranscriptionProvider {
    private let settings: TranscriptionSettings
    private let encodeAudio: @Sendable (TranscriptionAudio) throws -> CloudEncodedAudio
    private let apiKey: @Sendable () async throws -> String
    private let session: URLSession
    private let evidenceDirectory: URL
    private let onProgress: @Sendable (TranscriptionProgress) -> Void
    private let wait: @Sendable (TimeInterval) async throws -> Void

    public init(settings: TranscriptionSettings, apiKey: @escaping @Sendable () async throws -> String,
                encodeAudio: @escaping @Sendable (TranscriptionAudio) throws -> CloudEncodedAudio,
                session: URLSession = .shared, evidenceDirectory: URL? = nil, mediaID: UUID = UUID(),
                onProgress: @escaping @Sendable (TranscriptionProgress) -> Void = { _ in },
                wait: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) throws {
        try settings.validate()
        guard settings.provider == .openAICompatible,
              settings.cloud?.protocolKind == .audioTranscriptions else {
            throw CloudTranscriptionError.invalidConfiguration
        }
        self.encodeAudio = encodeAudio
        self.settings = settings
        self.apiKey = apiKey
        self.session = session
        self.wait = wait
        self.onProgress = onProgress
        self.evidenceDirectory = CloudTranscriptionEvidence.directory(in: evidenceDirectory, mediaID: mediaID)
    }

    public func transcribe(audio: TranscriptionAudio, context: TranscriptionRunContext = .empty) async throws -> TranscriptionEvidence {
        try await CloudTranscriptionEvidence.transcribe(audio: audio, settings: settings, directory: evidenceDirectory,
                                                       progress: onProgress) { cloud, _ in
            let encoded = try encodeAudio(audio)
            guard !encoded.data.isEmpty else { throw CloudTranscriptionError.emptyAudio }
            guard encoded.data.count <= 25_000_000 else { throw CloudTranscriptionError.uploadTooLarge }
            return try await CloudAudioUpload.sendMultipart(to: cloud.baseURL.appendingPathComponent("audio/transcriptions"),
                serviceID: cloud.serviceID, session: session, apiKey: apiKey, progress: onProgress, wait: wait) {
                try writeMultipart(encoded: encoded, to: $0, boundary: $1)
            }
        } decode: { data, evidence in
            let result = try JSONDecoder().decode(TranscriptionResponse.self, from: data)
            evidence.partialDecodedText = result.text
            evidence.detectedLanguage = result.language
            let mappedSegments = Self.buildSegments(from: result)
            evidence.cloudResult = .init(text: result.text, segments: mappedSegments, timingSource: .service)
        }
    }

    func writeMultipart(encoded: CloudEncodedAudio, to url: URL, boundary: String) throws {
        var fields = [("model", settings.modelID), ("response_format", "verbose_json"),
                      ("timestamp_granularities[]", "segment"), ("timestamp_granularities[]", "word"),
                      ("temperature", "0")]
        if let language = settings.languageCode { fields.append(("language", language)) }
        if let prompt = settings.prompt { fields.append(("prompt", prompt)) }
        try encoded.writeMultipart(fields: fields, to: url, boundary: boundary)
    }

    private static func buildSegments(from response: TranscriptionResponse) -> [CloudTranscriptionResult.Segment] {
        let topWords = response.words ?? []
        var cursor = 0
        return response.segments.map { segment in
            let candidateWords: [TranscriptionResponse.Word]
            if let nested = segment.words, !nested.isEmpty {
                candidateWords = nested
            } else if !topWords.isEmpty {
                var slice: [TranscriptionResponse.Word] = []
                while cursor < topWords.count {
                    let word = topWords[cursor]
                    if word.start >= segment.end + 0.05 && !slice.isEmpty { break }
                    if word.end <= segment.start - 0.15 { cursor += 1; continue }
                    if word.start <= segment.end + 0.05 {
                        slice.append(word)
                        cursor += 1
                    } else {
                        break
                    }
                }
                candidateWords = slice
            } else {
                candidateWords = []
            }
            let alignedWords = CloudTranscriptionAlignment.alignWords(candidateWords.map {
                .init(text: $0.word, start: $0.start, end: $0.end, probability: $0.probability)
            }, to: segment.text)
            return CloudTranscriptionResult.Segment(
                start: segment.start, end: segment.end, text: segment.text,
                words: alignedWords, speaker: segment.speaker,
                averageLogProbability: segment.avg_logprob, noSpeechProbability: segment.no_speech_prob
            )
        }
    }
}

private struct TranscriptionResponse: Decodable {
    let text: String
    let language: String?
    let segments: [Segment]
    let words: [Word]?

    struct Segment: Decodable {
        let start: Double
        let end: Double
        let text: String
        let speaker: String?
        let avg_logprob: Double?
        let no_speech_prob: Double?
        let words: [Word]?
    }

    struct Word: Decodable {
        let word: String
        let start: Double
        let end: Double
        let probability: Double?
    }
}
