import Foundation
import VoxlineCore

/// Unified cloud ASR provider dispatching OpenAI, Deepgram, ElevenLabs, Gemini, and DashScope protocols.
public struct CloudTranscriptionProvider: TranscriptionProvider {
    private static let elevenLabsDisallowedKeytermChars = CharacterSet(charactersIn: "<>{}[]\\")
    private let settings: TranscriptionSettings
    private let cloud: CloudTranscriptionConfiguration
    private let apiKey: @Sendable () async throws -> String
    private let encodeAudio: (@Sendable (TranscriptionAudio) throws -> CloudEncodedAudio)?
    private let padShortAudio: (@Sendable (TranscriptionAudio) throws -> Data)?
    private let session: URLSession
    private let evidenceDirectory: URL
    private let onProgress: @Sendable (TranscriptionProgress) -> Void
    private let wait: @Sendable (TimeInterval) async throws -> Void

    public init(settings: TranscriptionSettings, apiKey: @escaping @Sendable () async throws -> String,
                encodeAudio: (@Sendable (TranscriptionAudio) throws -> CloudEncodedAudio)? = nil,
                padShortAudio: (@Sendable (TranscriptionAudio) throws -> Data)? = nil,
                session: URLSession = .shared, evidenceDirectory: URL? = nil, mediaID: UUID = UUID(),
                onProgress: @escaping @Sendable (TranscriptionProgress) -> Void = { _ in },
                wait: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) throws {
        try settings.validate()
        guard settings.provider == .openAICompatible, let cloud = settings.cloud else {
            throw CloudTranscriptionError.invalidConfiguration
        }
        if cloud.protocolKind.usesSpeechChunks {
            guard padShortAudio != nil else { throw CloudTranscriptionError.invalidConfiguration }
        } else {
            guard encodeAudio != nil else { throw CloudTranscriptionError.invalidConfiguration }
        }
        self.settings = settings
        self.cloud = cloud
        self.apiKey = apiKey
        self.encodeAudio = encodeAudio
        self.padShortAudio = padShortAudio
        self.session = session
        self.onProgress = onProgress
        self.wait = wait
        self.evidenceDirectory = CloudTranscriptionEvidence.directory(in: evidenceDirectory, mediaID: mediaID)
    }

    public func transcribe(audio: TranscriptionAudio, context: TranscriptionRunContext = .empty) async throws -> TranscriptionEvidence {
        try await CloudTranscriptionEvidence.transcribe(audio: audio, settings: settings, directory: evidenceDirectory,
                                                       progress: onProgress) { cloud, size in
            try await upload(audio: audio, cloud: cloud, fileSize: size)
        } decode: { data, evidence in
            try decode(data: data, protocolKind: cloud.protocolKind, into: &evidence)
        }
    }

    private func upload(audio: TranscriptionAudio, cloud: CloudTranscriptionConfiguration, fileSize: Int) async throws -> Data {
        switch cloud.protocolKind {
        case .audioTranscriptions:
            let encoded = try encodedAudio(for: audio, maxBytes: 25_000_000)
            return try await CloudAudioUpload.sendMultipart(to: cloud.baseURL.appendingPathComponent("audio/transcriptions"),
                serviceID: cloud.serviceID, session: session, apiKey: apiKey, progress: onProgress, wait: wait) {
                try writeMultipart(encoded: encoded, to: $0, boundary: $1)
            }
        case .deepgram:
            let encoded = try encodedAudio(for: audio)
            let request = try deepgramRequest(baseURL: cloud.baseURL, contentType: encoded.contentType)
            return try await CloudAudioUpload.data(encoded.data).send(request, serviceID: cloud.serviceID,
                session: session, authorization: .token, apiKey: apiKey, progress: onProgress, wait: wait)
        case .elevenLabs:
            let encoded = try encodedAudio(for: audio)
            return try await CloudAudioUpload.sendMultipart(to: cloud.baseURL.appendingPathComponent("speech-to-text"),
                serviceID: cloud.serviceID, session: session, authorization: .xiAPIKey, apiKey: apiKey, progress: onProgress, wait: wait) {
                try writeMultipart(encoded: encoded, to: $0, boundary: $1)
            }
        case .geminiAudioChat, .qwenDashScope:
            // Twenty seconds of 16 kHz PCM16 WAV (~640 KB) stays well below both vendors' JSON payload ceilings.
            guard fileSize <= 2_000_000 else { throw CloudTranscriptionError.uploadTooLarge }
            let audioData = cloud.protocolKind == .qwenDashScope && audio.durationMilliseconds < 1_000
                ? try padShortAudio!(audio) : try Data(contentsOf: audio.localURL)
            let payload = try audioChatRequestBody(audioData: audioData, duration: Double(audio.durationMilliseconds) / 1000)
            let endpoint: URL = switch cloud.protocolKind {
            case .geminiAudioChat:
                cloud.baseURL.appendingPathComponent("chat/completions")
            default:
                cloud.baseURL.path.hasSuffix("/services/aigc/multimodal-generation/generation")
                    ? cloud.baseURL : cloud.baseURL.appendingPathComponent("services/aigc/multimodal-generation/generation")
            }
            var request = URLRequest(url: endpoint, timeoutInterval: 300)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            return try await CloudAudioUpload.data(payload).send(request, serviceID: cloud.serviceID,
                session: session, apiKey: apiKey, progress: onProgress, wait: wait)
        }
    }

    private func encodedAudio(for audio: TranscriptionAudio, maxBytes: Int? = nil) throws -> CloudEncodedAudio {
        guard let encodeAudio else { throw CloudTranscriptionError.invalidConfiguration }
        let encoded = try encodeAudio(audio)
        guard !encoded.data.isEmpty else { throw CloudTranscriptionError.emptyAudio }
        if let maxBytes, encoded.data.count > maxBytes { throw CloudTranscriptionError.uploadTooLarge }
        return encoded
    }

    func writeMultipart(encoded: CloudEncodedAudio, to url: URL, boundary: String) throws {
        var fields: [(String, String)]
        switch cloud.protocolKind {
        case .audioTranscriptions:
            fields = [("model", settings.modelID), ("response_format", "verbose_json"),
                      ("timestamp_granularities[]", "segment"), ("timestamp_granularities[]", "word"),
                      ("temperature", "0")]
            if let language = settings.languageCode { fields.append(("language", language)) }
            if let prompt = settings.prompt { fields.append(("prompt", prompt)) }
        case .elevenLabs:
            fields = [("model_id", settings.modelID), ("diarize", "true"), ("timestamps_granularity", "word")]
            if let language = settings.languageCode { fields.append(("language_code", language)) }
            for term in CloudPromptKeyterms.parse(settings.prompt, maxCount: 100, maxLength: 50,
                                                  disallowedCharacters: Self.elevenLabsDisallowedKeytermChars) {
                fields.append(("keyterms", term))
            }
        default:
            throw CloudTranscriptionError.invalidConfiguration
        }
        try encoded.writeMultipart(fields: fields, to: url, boundary: boundary)
    }

    private func deepgramRequest(baseURL: URL, contentType: String) throws -> URLRequest {
        guard var components = URLComponents(url: baseURL.appendingPathComponent("listen"), resolvingAgainstBaseURL: false) else {
            throw CloudTranscriptionError.invalidConfiguration
        }
        var items = components.queryItems ?? []
        items.append(contentsOf: [
            URLQueryItem(name: "model", value: settings.modelID),
            URLQueryItem(name: "smart_format", value: "true"),
            URLQueryItem(name: "punctuate", value: "true"),
            URLQueryItem(name: "utterances", value: "true"),
            URLQueryItem(name: "diarize", value: "true"),
            settings.languageCode.map { URLQueryItem(name: "language", value: $0) }
                ?? URLQueryItem(name: "detect_language", value: "true")
        ])
        for term in CloudPromptKeyterms.parse(settings.prompt, maxCount: 100, maxLength: 60) {
            items.append(URLQueryItem(name: "keyterm", value: term))
        }
        components.queryItems = items
        guard let url = components.url else { throw CloudTranscriptionError.invalidConfiguration }
        var request = URLRequest(url: url, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        return request
    }

    func audioChatRequestBody(audioData: Data, duration: Double) throws -> Data {
        let base64 = audioData.base64EncodedString()
        if cloud.protocolKind == .geminiAudioChat {
            let language = settings.languageCode.map { "The speech language is \($0)." } ?? "Detect the speech language."
            var parts = [
                "Transcribe only audible speech in its original language.", language,
                "Return JSON matching the schema. Times are seconds relative to this audio within 0...\(duration). Segments must be ordered, non-overlapping and contain all text. For silence return empty text and segments. Do not translate, invent speech, or add commentary."
            ]
            if let prompt = settings.prompt { parts.append("Vocabulary and style hint: \(prompt)") }
            let payload: [String: Any] = [
                "model": settings.modelID, "stream": false,
                "messages": [["role": "user", "content": [
                    ["type": "text", "text": parts.joined(separator: " ")],
                    ["type": "input_audio", "input_audio": ["data": base64, "format": "wav"]]
                ]]],
                "response_format": ["type": "json_schema", "json_schema": [
                    "name": "transcription", "strict": true,
                    "schema": [
                        "type": "object", "required": ["text", "segments"], "additionalProperties": false,
                        "properties": [
                            "text": ["type": "string"],
                            "segments": ["type": "array", "items": [
                                "type": "object", "required": ["start", "end", "text"], "additionalProperties": false,
                                "properties": ["start": ["type": "number"], "end": ["type": "number"], "text": ["type": "string"]]
                            ]]
                        ]
                    ]
                ]]
            ]
            return try JSONSerialization.data(withJSONObject: payload, options: .withoutEscapingSlashes)
        }
        var messages: [[String: Any]] = []
        if let prompt = settings.prompt { messages.append(["role": "system", "content": [["text": prompt]]]) }
        messages.append(["role": "user", "content": [["audio": "data:audio/wav;base64,\(base64)"]]])
        var asrOptions: [String: Any] = ["enable_itn": true]
        if let language = settings.languageCode { asrOptions["language"] = language }
        let payload: [String: Any] = [
            "model": settings.modelID,
            "input": ["messages": messages],
            "parameters": ["result_format": "message", "asr_options": asrOptions]
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: .withoutEscapingSlashes)
    }

    private func decode(data: Data, protocolKind: CloudTranscriptionProtocol, into evidence: inout TranscriptionEvidence) throws {
        let decoder = JSONDecoder()
        switch protocolKind {
        case .audioTranscriptions:
            let result = try decoder.decode(OpenAIResponse.self, from: data)
            evidence.partialDecodedText = result.text
            evidence.detectedLanguage = result.language
            evidence.cloudResult = .init(text: result.text, segments: Self.buildOpenAISegments(from: result), timingSource: .service)
        case .deepgram:
            let parsed = try decoder.decode(DeepgramResponse.self, from: data)
            let channel = parsed.results.channels.first
            let alternative = channel?.alternatives.first
            evidence.detectedLanguage = channel?.detected_language
            let fullText = alternative?.transcript ?? parsed.results.utterances?.map(\.transcript).joined(separator: " ") ?? ""
            evidence.partialDecodedText = fullText
            let segments = Self.buildDeepgramSegments(utterances: parsed.results.utterances, alternative: alternative)
            let transcript = segments.isEmpty ? fullText : segments.map(\.text).joined(separator: " ")
            evidence.cloudResult = .init(text: transcript, segments: segments, timingSource: .service)
        case .elevenLabs:
            let parsed = try decoder.decode(ElevenLabsResponse.self, from: data)
            evidence.partialDecodedText = parsed.text
            evidence.detectedLanguage = parsed.language_code
            let segments = Self.groupElevenLabsSegments(from: parsed.words)
            let transcript = segments.isEmpty ? parsed.text : segments.map(\.text).joined()
            evidence.cloudResult = .init(text: transcript, segments: segments, timingSource: .service)
        case .geminiAudioChat:
            let response = try decoder.decode(ChatResponse.self, from: data)
            guard response.choices.count == 1, let choice = response.choices.first else { throw CloudTranscriptionError.invalidResponse }
            evidence.partialDecodedText = choice.message.content
            guard choice.finish_reason == "stop" else { throw CloudTranscriptionError.incompleteResponse(choice.finish_reason ?? "missing") }
            guard let content = choice.message.content else { throw CloudTranscriptionError.invalidResponse }
            let value = try decoder.decode(GeminiTranscript.self, from: Data(content.utf8))
            evidence.cloudResult = .init(text: value.text, segments: value.segments?.map {
                .init(start: $0.start, end: $0.end, text: $0.text)
            }, timingSource: value.segments == nil ? .audioRange : .modelGenerated)
        case .qwenDashScope:
            let response = try decoder.decode(DashScopeResponse.self, from: data)
            guard response.output.choices.count == 1, let choice = response.output.choices.first else { throw CloudTranscriptionError.invalidResponse }
            let text = choice.message.content.compactMap(\.text).joined()
            if let finish = choice.finish_reason, finish != "stop" { throw CloudTranscriptionError.incompleteResponse(finish) }
            evidence.partialDecodedText = text
            evidence.detectedLanguage = choice.message.annotations?.first(where: { $0.language != nil })?.language
            evidence.cloudResult = .init(text: text, segments: nil, timingSource: .audioRange)
        }
    }

    private static func buildOpenAISegments(from response: OpenAIResponse) -> [CloudTranscriptionResult.Segment] {
        let topWords = response.words ?? []
        var cursor = 0
        return response.segments.map { segment in
            let candidateWords: [OpenAIResponse.Word]
            if let nested = segment.words, !nested.isEmpty {
                candidateWords = nested
            } else if !topWords.isEmpty {
                var slice: [OpenAIResponse.Word] = []
                while cursor < topWords.count {
                    let word = topWords[cursor]
                    if word.start >= segment.end + 0.05 && !slice.isEmpty { break }
                    if word.end <= segment.start - 0.15 { cursor += 1; continue }
                    guard word.start <= segment.end + 0.05 else { break }
                    slice.append(word); cursor += 1
                }
                candidateWords = slice
            } else {
                candidateWords = []
            }
            let alignedWords = CloudTranscriptionAlignment.alignWords(candidateWords.map {
                .init(text: $0.word, start: $0.start, end: $0.end, probability: $0.probability)
            }, to: segment.text)
            return .init(start: segment.start, end: segment.end, text: segment.text, words: alignedWords,
                         speaker: segment.speaker, averageLogProbability: segment.avg_logprob, noSpeechProbability: segment.no_speech_prob)
        }
    }

    private static func buildDeepgramSegments(utterances: [DeepgramResponse.Utterance]?,
                                              alternative: DeepgramResponse.Alternative?) -> [CloudTranscriptionResult.Segment] {
        func align(_ words: [DeepgramResponse.Word]?, to text: String) -> [CloudTranscriptionResult.Word]? {
            guard let words, !words.isEmpty else { return nil }
            return CloudTranscriptionAlignment.alignWords(words.map {
                .init(text: $0.punctuated_word ?? $0.word, start: $0.start, end: $0.end, probability: $0.confidence)
            }, to: text)
        }
        if let utterances, !utterances.isEmpty {
            return utterances.compactMap { utterance in
                let trimmed = utterance.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return .init(start: utterance.start, end: utterance.end, text: trimmed,
                             words: align(utterance.words, to: utterance.transcript),
                             speaker: utterance.speaker.map { "Speaker \($0 + 1)" })
            }
        }
        guard let alternative else { return [] }
        let trimmed = alternative.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let first = alternative.words?.first, let last = alternative.words?.last else { return [] }
        return [.init(start: first.start, end: last.end, text: trimmed, words: align(alternative.words, to: trimmed),
                      speaker: first.speaker.map { "Speaker \($0 + 1)" })]
    }

    private static func groupElevenLabsSegments(from tokens: [ElevenLabsResponse.Word]?) -> [CloudTranscriptionResult.Segment] {
        guard let tokens, !tokens.isEmpty else { return [] }
        // Merge spacing tokens onto adjacent words so each segment preserves exact word timing and spacing.
        var segments: [CloudTranscriptionResult.Segment] = []
        var currentWords: [CloudTranscriptionResult.Word] = []
        var currentSpeaker: String?
        var pendingLeadingSpace = ""

        func flush() {
            guard let first = currentWords.first, let last = currentWords.last else { return }
            let text = currentWords.map(\.text).joined()
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let speaker: String? = currentSpeaker.flatMap { raw in
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return nil }
                    if trimmed.lowercased().hasPrefix("speaker_"), let n = Int(trimmed.dropFirst(8)) { return "Speaker \(n + 1)" }
                    return trimmed
                }
                segments.append(.init(start: first.start, end: last.end, text: text, words: currentWords, speaker: speaker))
            }
            currentWords.removeAll(keepingCapacity: true)
        }

        for token in tokens where token.type != "audio_event" {
            if token.type == "spacing" || token.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let last = currentWords.last {
                    currentWords[currentWords.count - 1] = .init(text: last.text + token.text,
                        start: last.start, end: last.end, probability: last.probability)
                } else {
                    pendingLeadingSpace += token.text
                }
                continue
            }
            guard let start = token.start, let end = token.end else { continue }
            if (!currentWords.isEmpty && token.speaker_id != currentSpeaker) || (currentWords.last.map { start - $0.end >= 1.0 } ?? false) {
                flush()
                pendingLeadingSpace = ""
            }
            if currentWords.isEmpty { currentSpeaker = token.speaker_id }
            currentWords.append(.init(text: pendingLeadingSpace + token.text, start: start, end: max(start, end), probability: 1.0))
            pendingLeadingSpace = ""
        }
        flush()
        return segments
    }
}

private struct OpenAIResponse: Decodable {
    let text: String
    let language: String?
    let segments: [Segment]
    let words: [Word]?
    struct Segment: Decodable {
        let start, end: Double
        let text: String
        let speaker: String?
        let avg_logprob, no_speech_prob: Double?
        let words: [Word]?
    }
    struct Word: Decodable { let word: String; let start, end: Double; let probability: Double? }
}

private struct DeepgramResponse: Decodable {
    let results: Results
    struct Results: Decodable { let channels: [Channel]; let utterances: [Utterance]? }
    struct Channel: Decodable { let detected_language: String?; let alternatives: [Alternative] }
    struct Alternative: Decodable { let transcript: String; let words: [Word]? }
    struct Utterance: Decodable { let start, end: Double; let transcript: String; let speaker: Int?; let words: [Word]? }
    struct Word: Decodable { let word: String; let punctuated_word: String?; let start, end: Double; let confidence: Double?; let speaker: Int? }
}

private struct ElevenLabsResponse: Decodable {
    let language_code: String?
    let text: String
    let words: [Word]?
    struct Word: Decodable { let text: String; let start, end: Double?; let type: String; let speaker_id: String? }
}

private struct ChatResponse: Decodable {
    let choices: [Choice]
    struct Choice: Decodable {
        let message: Message; let finish_reason: String?
        struct Message: Decodable { let content: String? }
    }
}

private struct DashScopeResponse: Decodable {
    let output: Output
    struct Output: Decodable { let choices: [Choice] }
    struct Choice: Decodable {
        let finish_reason: String?; let message: Message
        struct Message: Decodable { let content: [ContentPart]; let annotations: [Annotation]? }
        struct ContentPart: Decodable { let text: String? }
        struct Annotation: Decodable { let language: String? }
    }
}

private struct GeminiTranscript: Decodable {
    let text: String
    let segments: [Segment]?
    struct Segment: Decodable { let start, end: Double; let text: String }
    private enum CodingKeys: String, CodingKey { case text, segments }
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        do { segments = try container.decodeIfPresent([Segment].self, forKey: .segments) }
        catch is DecodingError { segments = nil }
    }
}
