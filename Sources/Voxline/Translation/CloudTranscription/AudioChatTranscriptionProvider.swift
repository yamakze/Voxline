import Foundation
import VoxlineCore

/// Speech-chunk cloud providers: Gemini structured audio chat and Alibaba DashScope native ASR.
public struct AudioChatTranscriptionProvider: TranscriptionProvider {
    private let settings: TranscriptionSettings
    private let apiKey: @Sendable () async throws -> String
    private let session: URLSession
    private let evidenceDirectory: URL
    private let onProgress: @Sendable (TranscriptionProgress) -> Void
    private let padShortAudio: @Sendable (TranscriptionAudio) throws -> Data
    private let wait: @Sendable (TimeInterval) async throws -> Void

    public init(settings: TranscriptionSettings, apiKey: @escaping @Sendable () async throws -> String,
                padShortAudio: @escaping @Sendable (TranscriptionAudio) throws -> Data, session: URLSession = .shared,
                evidenceDirectory: URL? = nil, mediaID: UUID = UUID(),
                onProgress: @escaping @Sendable (TranscriptionProgress) -> Void = { _ in },
                wait: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) throws {
        try settings.validate()
        guard settings.cloud?.protocolKind.usesSpeechChunks == true else { throw CloudTranscriptionError.invalidConfiguration }
        self.settings = settings; self.apiKey = apiKey; self.session = session
        self.onProgress = onProgress; self.wait = wait
        self.padShortAudio = padShortAudio
        self.evidenceDirectory = (evidenceDirectory ?? URL.cachesDirectory.appendingPathComponent(TranscriptionEvidenceCodec.directoryPath))
            .appendingPathComponent(mediaID.uuidString)
    }

    public func transcribe(audio: TranscriptionAudio, context: TranscriptionRunContext = .empty) async throws -> TranscriptionEvidence {
        var evidence = TranscriptionEvidence(settings: settings, audio: audio)
        do {
            try Task.checkCancellation()
            if audio.isSilent {
                evidence.cloudResult = .init(text: "", segments: nil, timingSource: .audioRange)
            } else {
                guard audio.durationMilliseconds <= CloudTranscriptionProtocol.maxSpeechChunkMilliseconds else {
                    throw CloudTranscriptionError.audioChunkTooLong
                }
                onProgress(.readingAudio)
                guard let cloud = settings.cloud else { throw CloudTranscriptionError.invalidConfiguration }
                let size = try audio.localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard let size, size > 0 else { throw CloudTranscriptionError.emptyAudio }
                // Twenty seconds of 16 kHz PCM16 WAV (~640 KB) stays well below both vendors' JSON payload ceilings.
                guard size <= 2_000_000 else { throw CloudTranscriptionError.uploadTooLarge }
                let audioData = cloud.protocolKind == .qwenDashScope && audio.durationMilliseconds < 1000
                    ? try padShortAudio(audio) : try Data(contentsOf: audio.localURL)
                let payload = try requestBody(audioData: audioData, duration: Double(audio.durationMilliseconds) / 1000, context: context)
                let endpoint = Self.endpointURL(baseURL: cloud.baseURL, protocolKind: cloud.protocolKind)
                var request = URLRequest(url: endpoint)
                request.httpMethod = "POST"; request.timeoutInterval = 300
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let responseData = try await CloudAudioUpload.data(payload).send(request, serviceID: cloud.serviceID,
                    session: session, apiKey: apiKey, progress: onProgress, wait: wait)
                // Preserve successful raw recognition even if structural parsing or timing later fails.
                CloudTranscriptionEvidence.recordResponse(responseData, to: evidenceDirectory)
                if cloud.protocolKind == .geminiAudioChat {
                    let response = try JSONDecoder().decode(ChatResponse.self, from: responseData)
                    guard response.choices.count == 1, let choice = response.choices.first else { throw CloudTranscriptionError.invalidResponse }
                    evidence.partialDecodedText = choice.message.content
                    guard choice.finish_reason == "stop" else { throw CloudTranscriptionError.incompleteResponse(choice.finish_reason ?? "missing") }
                    guard let content = choice.message.content else { throw CloudTranscriptionError.invalidResponse }
                    let value = try JSONDecoder().decode(GeminiTranscript.self, from: Data(content.utf8))
                    evidence.cloudResult = .init(text: value.text, segments: value.segments?.map {
                        .init(start: $0.start, end: $0.end, text: $0.text)
                    }, timingSource: value.segments == nil ? .audioRange : .modelGenerated)
                } else {
                    let parsed = try Self.parseDashScopeResponse(responseData)
                    evidence.partialDecodedText = parsed.text
                    evidence.detectedLanguage = parsed.language
                    evidence.cloudResult = parsed.result
                }
            }
            try Task.checkCancellation()
            evidence = try CloudTranscriptionAlignment.completedEvidence(from: evidence)
            CloudTranscriptionEvidence.recordCompleted(evidence, to: evidenceDirectory)
            onProgress(.completed(segmentCount: evidence.segments.count))
            return evidence
        } catch {
            throw CloudTranscriptionEvidence.fail(error: error, evidence: &evidence, directory: evidenceDirectory)
        }
    }

    static func endpointURL(baseURL: URL, protocolKind: CloudTranscriptionProtocol) -> URL {
        switch protocolKind {
        case .geminiAudioChat:
            return baseURL.appendingPathComponent("chat/completions")
        case .qwenDashScope:
            if baseURL.path.hasSuffix("/services/aigc/multimodal-generation/generation") { return baseURL }
            return baseURL.appendingPathComponent("services/aigc/multimodal-generation/generation")
        default:
            return baseURL
        }
    }

    func requestBody(audioData: Data, duration: Double, context: TranscriptionRunContext = .empty) throws -> Data {
        guard let cloud = settings.cloud else { throw CloudTranscriptionError.invalidConfiguration }
        let base64 = audioData.base64EncodedString()
        if cloud.protocolKind == .geminiAudioChat {
            var payload: [String: Any] = ["model": settings.modelID, "stream": false]
            let language = settings.languageCode.map { "The speech language is \($0)." } ?? "Detect the speech language."
            var parts = [
                "Transcribe only audible speech in its original language.",
                language,
                "Return JSON matching the schema. Times are seconds relative to this audio within 0...\(duration). Segments must be ordered, non-overlapping and contain all text. For silence return empty text and segments. Do not translate, invent speech, or add commentary."
            ]
            if let prompt = settings.prompt {
                parts.append("Vocabulary and style hint: \(prompt)")
            }
            if let previous = context.previousText?.trimmingCharacters(in: .whitespacesAndNewlines), !previous.isEmpty {
                parts.append("Previous context (read-only continuity hint; never repeat it): \(previous)")
            }
            payload["messages"] = [["role": "user", "content": [
                ["type": "text", "text": parts.joined(separator: " ")],
                ["type": "input_audio", "input_audio": ["data": base64, "format": "wav"]]
            ]]]
            payload["response_format"] = [
                "type": "json_schema",
                "json_schema": [
                    "name": "transcription",
                    "strict": true,
                    "schema": [
                        "type": "object",
                        "properties": [
                            "text": ["type": "string"],
                            "segments": [
                                "type": "array",
                                "items": [
                                    "type": "object",
                                    "properties": [
                                        "start": ["type": "number"],
                                        "end": ["type": "number"],
                                        "text": ["type": "string"]
                                    ],
                                    "required": ["start", "end", "text"],
                                    "additionalProperties": false
                                ]
                            ]
                        ],
                        "required": ["text", "segments"],
                        "additionalProperties": false
                    ]
                ]
            ]
            return try JSONSerialization.data(withJSONObject: payload, options: .withoutEscapingSlashes)
        } else {
            var messages: [[String: Any]] = []
            if let prompt = settings.prompt {
                messages.append(["role": "system", "content": [["text": prompt]]])
            }
            messages.append(["role": "user", "content": [["audio": "data:audio/wav;base64,\(base64)"]]])
            var asrOptions: [String: Any] = ["enable_itn": true, "enable_words": true]
            if let language = settings.languageCode { asrOptions["language"] = language }
            let payload: [String: Any] = [
                "model": settings.modelID,
                "input": ["messages": messages],
                "parameters": ["asr_options": asrOptions]
            ]
            return try JSONSerialization.data(withJSONObject: payload, options: .withoutEscapingSlashes)
        }
    }

    private static func parseDashScopeResponse(_ data: Data) throws -> (text: String, language: String?, result: CloudTranscriptionResult) {
        let response = try JSONDecoder().decode(DashScopeResponse.self, from: data)
        if let sentences = response.output.sentences ?? response.output.results?.first?.sentences, !sentences.isEmpty {
            let mapped = sentences.compactMap { sentence -> CloudTranscriptionResult.Segment? in
                guard !sentence.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                let words = sentence.words?.map {
                    CloudTranscriptionResult.Word(text: $0.text + ($0.punctuation ?? ""),
                        start: Double($0.begin_time) / 1000.0, end: Double($0.end_time) / 1000.0)
                }
                return CloudTranscriptionResult.Segment(start: Double(sentence.begin_time) / 1000.0,
                    end: Double(sentence.end_time) / 1000.0, text: sentence.text, words: words)
            }
            let text = mapped.map(\.text).joined()
            let language = response.output.choices?.first?.message.annotations?.first(where: { $0.language != nil })?.language
            return (text, language, .init(text: text, segments: mapped, timingSource: .service))
        }
        guard let choices = response.output.choices, choices.count == 1, let choice = choices.first else {
            throw CloudTranscriptionError.invalidResponse
        }
        let text = choice.message.content.compactMap(\.text).joined()
        if let finish = choice.finish_reason, finish != "stop" {
            throw CloudTranscriptionError.incompleteResponse(finish)
        }
        let language = choice.message.annotations?.first(where: { $0.language != nil })?.language
        return (text, language, .init(text: text, segments: nil, timingSource: .audioRange))
    }
}

private struct ChatResponse: Decodable {
    let choices: [Choice]
    struct Choice: Decodable {
        let message: Message
        let finish_reason: String?
        struct Message: Decodable { let content: String? }
    }
}

private struct DashScopeResponse: Decodable {
    let output: Output
    struct Output: Decodable {
        let choices: [Choice]?
        let sentences: [Sentence]?
        let results: [ResultEntry]?
    }
    struct Choice: Decodable {
        let finish_reason: String?
        let message: Message
        struct Message: Decodable {
            let content: [ContentPart]
            let annotations: [Annotation]?
        }
        struct ContentPart: Decodable { let text: String? }
        struct Annotation: Decodable { let language: String? }
    }
    struct ResultEntry: Decodable { let sentences: [Sentence]? }
    struct Sentence: Decodable {
        let begin_time: Int
        let end_time: Int
        let text: String
        let words: [Word]?
        struct Word: Decodable {
            let begin_time: Int
            let end_time: Int
            let text: String
            let punctuation: String?
        }
    }
}

private struct GeminiTranscript: Decodable {
    let text: String
    let segments: [Segment]?
    struct Segment: Decodable { let start: Double; let end: Double; let text: String }

    private enum CodingKeys: String, CodingKey { case text, segments }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        do { segments = try container.decodeIfPresent([Segment].self, forKey: .segments) }
        catch is DecodingError {
            // Optional model annotations may be incomplete; the raw response is retained.
            // The provider marks this as audio-range timing rather than precise alignment.
            segments = nil
        }
    }
}
