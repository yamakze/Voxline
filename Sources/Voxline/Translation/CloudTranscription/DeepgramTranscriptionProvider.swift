import Foundation
import VoxlineCore

/// Deepgram REST pre-recorded transcription (`POST /v1/listen`) with word timestamps, speaker diarization and keyterms.
public struct DeepgramTranscriptionProvider: TranscriptionProvider {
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
        guard settings.provider == .openAICompatible, settings.cloud?.protocolKind == .deepgram else {
            throw CloudTranscriptionError.invalidConfiguration
        }
        self.settings = settings
        self.apiKey = apiKey
        self.encodeAudio = encodeAudio
        self.session = session
        self.onProgress = onProgress
        self.wait = wait
        self.evidenceDirectory = (evidenceDirectory ?? URL.cachesDirectory.appendingPathComponent(TranscriptionEvidenceCodec.directoryPath))
            .appendingPathComponent(mediaID.uuidString)
    }

    public func transcribe(audio: TranscriptionAudio, context: TranscriptionRunContext = .empty) async throws -> TranscriptionEvidence {
        var evidence = TranscriptionEvidence(settings: settings, audio: audio)
        do {
            try Task.checkCancellation()
            onProgress(.readingAudio)
            let size = try audio.localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard let size, size > 0 else { throw CloudTranscriptionError.emptyAudio }
            let encoded = try encodeAudio(audio)
            guard !encoded.data.isEmpty else { throw CloudTranscriptionError.emptyAudio }
            guard let cloud = settings.cloud else { throw CloudTranscriptionError.invalidConfiguration }
            let request = try buildRequest(baseURL: cloud.baseURL, contentType: encoded.contentType)
            let data = try await CloudAudioUpload.data(encoded.data).send(request, serviceID: cloud.serviceID,
                session: session, authorization: .token, apiKey: apiKey, progress: onProgress, wait: wait)
            CloudTranscriptionEvidence.recordResponse(data, to: evidenceDirectory)
            let parsed = try JSONDecoder().decode(DeepgramResponse.self, from: data)
            let channel = parsed.results.channels.first
            let alternative = channel?.alternatives.first
            evidence.detectedLanguage = channel?.detected_language
            let fullText = alternative?.transcript ?? parsed.results.utterances?.map(\.transcript).joined(separator: " ") ?? ""
            evidence.partialDecodedText = fullText
            let segments = Self.buildSegments(utterances: parsed.results.utterances, alternative: alternative)
            let transcript = segments.isEmpty ? fullText : segments.map(\.text).joined(separator: " ")
            evidence.cloudResult = .init(text: transcript, segments: segments, timingSource: .service)
            try Task.checkCancellation()
            evidence = try CloudTranscriptionAlignment.completedEvidence(from: evidence)
            CloudTranscriptionEvidence.recordCompleted(evidence, to: evidenceDirectory)
            onProgress(.completed(segmentCount: evidence.segments.count))
            return evidence
        } catch {
            throw CloudTranscriptionEvidence.fail(error: error, evidence: &evidence, directory: evidenceDirectory)
        }
    }

    func buildRequest(baseURL: URL, contentType: String) throws -> URLRequest {
        guard var components = URLComponents(url: baseURL.appendingPathComponent("listen"), resolvingAgainstBaseURL: false) else {
            throw CloudTranscriptionError.invalidConfiguration
        }
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "model", value: settings.modelID))
        items.append(URLQueryItem(name: "smart_format", value: "true"))
        items.append(URLQueryItem(name: "punctuate", value: "true"))
        items.append(URLQueryItem(name: "utterances", value: "true"))
        items.append(URLQueryItem(name: "diarize", value: "true"))
        if let language = settings.languageCode {
            items.append(URLQueryItem(name: "language", value: language))
        } else {
            items.append(URLQueryItem(name: "detect_language", value: "true"))
        }
        for term in CloudPromptKeyterms.parse(settings.prompt, maxCount: 100, maxLength: 60) {
            items.append(URLQueryItem(name: "keyterm", value: term))
        }
        components.queryItems = items
        guard let url = components.url else { throw CloudTranscriptionError.invalidConfiguration }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        return request
    }

    private static func buildSegments(utterances: [DeepgramResponse.Utterance]?,
                                      alternative: DeepgramResponse.Alternative?) -> [CloudTranscriptionResult.Segment] {
        if let utterances, !utterances.isEmpty {
            return utterances.compactMap { utterance in
                let trimmed = utterance.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                let words = alignWords(utterance.words ?? [], to: utterance.transcript)
                let speaker = utterance.speaker.map { "Speaker \($0 + 1)" }
                return CloudTranscriptionResult.Segment(start: utterance.start, end: utterance.end,
                    text: trimmed, words: words, speaker: speaker)
            }
        }
        guard let alternative else { return [] }
        let trimmed = alternative.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let first = alternative.words?.first, let last = alternative.words?.last else { return [] }
        let words = alignWords(alternative.words ?? [], to: trimmed)
        let speaker = first.speaker.map { "Speaker \($0 + 1)" }
        return [CloudTranscriptionResult.Segment(start: first.start, end: last.end, text: trimmed, words: words, speaker: speaker)]
    }

    private static func alignWords(_ words: [DeepgramResponse.Word], to text: String) -> [CloudTranscriptionResult.Word]? {
        guard !words.isEmpty else { return nil }
        let mapped = words.map {
            TranscriptionResponse.Word(word: $0.punctuated_word ?? $0.word, start: $0.start, end: $0.end, probability: $0.confidence)
        }
        return OpenAITranscriptionProvider.alignWords(mapped, to: text)
    }
}

private struct DeepgramResponse: Decodable {
    let results: Results
    struct Results: Decodable {
        let channels: [Channel]
        let utterances: [Utterance]?
    }
    struct Channel: Decodable {
        let detected_language: String?
        let alternatives: [Alternative]
    }
    struct Alternative: Decodable {
        let transcript: String
        let words: [Word]?
    }
    struct Utterance: Decodable {
        let start: Double
        let end: Double
        let transcript: String
        let speaker: Int?
        let words: [Word]?
    }
    struct Word: Decodable {
        let word: String
        let punctuated_word: String?
        let start: Double
        let end: Double
        let confidence: Double?
        let speaker: Int?
    }
}
