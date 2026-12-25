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
        self.evidenceDirectory = CloudTranscriptionEvidence.directory(in: evidenceDirectory, mediaID: mediaID)
    }

    public func transcribe(audio: TranscriptionAudio, context: TranscriptionRunContext = .empty) async throws -> TranscriptionEvidence {
        try await CloudTranscriptionEvidence.transcribe(audio: audio, settings: settings, directory: evidenceDirectory,
                                                       progress: onProgress) { cloud, size in
            // Twenty seconds of 16 kHz PCM16 WAV (~640 KB) stays well below both vendors' JSON payload ceilings.
            guard size <= 2_000_000 else { throw CloudTranscriptionError.uploadTooLarge }
            let audioData = cloud.protocolKind == .qwenDashScope && audio.durationMilliseconds < 1000
                ? try padShortAudio(audio) : try Data(contentsOf: audio.localURL)
            let payload = try requestBody(audioData: audioData, duration: Double(audio.durationMilliseconds) / 1000)
            let endpoint = Self.endpointURL(baseURL: cloud.baseURL, protocolKind: cloud.protocolKind)
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"; request.timeoutInterval = 300
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            return try await CloudAudioUpload.data(payload).send(request, serviceID: cloud.serviceID,
                session: session, apiKey: apiKey, progress: onProgress, wait: wait)
        } decode: { responseData, evidence in
            if settings.cloud?.protocolKind == .geminiAudioChat {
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

    func requestBody(audioData: Data, duration: Double) throws -> Data {
        guard let cloud = settings.cloud else { throw CloudTranscriptionError.invalidConfiguration }
        let base64 = audioData.base64EncodedString()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        if cloud.protocolKind == .geminiAudioChat {
            let language = settings.languageCode.map { "The speech language is \($0)." } ?? "Detect the speech language."
            var parts = [
                "Transcribe only audible speech in its original language.",
                language,
                "Return JSON matching the schema. Times are seconds relative to this audio within 0...\(duration). Segments must be ordered, non-overlapping and contain all text. For silence return empty text and segments. Do not translate, invent speech, or add commentary."
            ]
            if let prompt = settings.prompt {
                parts.append("Vocabulary and style hint: \(prompt)")
            }
            return try encoder.encode(GeminiRequest(model: settings.modelID, messages: [
                .init(content: [.init(type: "text", text: parts.joined(separator: " ")),
                                .init(type: "input_audio", input_audio: .init(data: base64))])
            ]))
        }
        var messages: [DashScopeRequest.Message] = []
        if let prompt = settings.prompt {
            messages.append(.init(role: "system", content: [["text": prompt]]))
        }
        messages.append(.init(role: "user", content: [["audio": "data:audio/wav;base64,\(base64)"]]))
        return try encoder.encode(DashScopeRequest(model: settings.modelID, input: .init(messages: messages),
            parameters: .init(asr_options: .init(language: settings.languageCode))))
    }

    private static func parseDashScopeResponse(_ data: Data) throws -> (text: String, language: String?, result: CloudTranscriptionResult) {
        let response = try JSONDecoder().decode(DashScopeResponse.self, from: data)
        guard response.output.choices.count == 1, let choice = response.output.choices.first else {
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

private struct DashScopeRequest: Encodable {
    let model: String
    let input: Input
    let parameters: Parameters
    struct Input: Encodable { let messages: [Message] }
    struct Message: Encodable { let role: String; let content: [[String: String]] }
    struct Parameters: Encodable {
        let result_format = "message"
        let asr_options: Options
    }
    struct Options: Encodable {
        let enable_itn = true
        let language: String?
    }
}

private struct GeminiRequest: Encodable {
    let model: String
    let stream = false
    let messages: [Message]
    let response_format = ResponseFormat()
    struct Message: Encodable {
        let role = "user"
        let content: [Part]
    }
    struct Part: Encodable {
        let type: String
        var text: String?
        var input_audio: Audio?
    }
    struct Audio: Encodable {
        let data: String
        let format = "wav"
    }
    struct ResponseFormat: Encodable {
        let type = "json_schema"
        let json_schema = Schema()
    }
    struct Schema: Encodable {
        let name = "transcription"
        let strict = true
        let schema = Object(properties: Properties(), required: ["text", "segments"])
    }
    struct Object<Properties: Encodable>: Encodable {
        let type = "object"
        let properties: Properties
        let required: [String]
        let additionalProperties = false
    }
    struct Properties: Encodable {
        let text = ["type": "string"]
        let segments = Segments()
    }
    struct Segments: Encodable {
        let type = "array"
        let items = Object(properties: ["start": ["type": "number"], "end": ["type": "number"],
                                        "text": ["type": "string"]], required: ["start", "end", "text"])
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
        let choices: [Choice]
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
