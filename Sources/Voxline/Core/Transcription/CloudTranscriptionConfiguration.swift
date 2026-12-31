import Foundation

public enum CloudTranscriptionProtocol: String, Codable, CaseIterable, Sendable {
    case audioTranscriptions, deepgram, elevenLabs, geminiAudioChat, qwenDashScope

    public static let maxSpeechChunkMilliseconds: Int64 = 20_000

    public var usesSpeechChunks: Bool {
        self == .geminiAudioChat || self == .qwenDashScope
    }

    public var languageIdentifiers: [String] {
        self == .qwenDashScope ? Self.qwenLanguages : Self.twoLetterLanguages
    }

    private static let twoLetterLanguages = Locale.LanguageCode.isoLanguageCodes.map(\.identifier)
        .filter { $0.count == 2 && $0.allSatisfy { $0.isASCII && $0.isLetter } }.sorted()
    private static let qwenLanguages = Array(Set(Locale.LanguageCode.isoLanguageCodes.map(\.identifier) + ["yue", "fil"]))
        .filter { (2...3).contains($0.count) && $0.allSatisfy { $0.isASCII && $0.isLetter } }.sorted()

    public var label: String {
        switch self {
        case .audioTranscriptions: "Audio Transcriptions"
        case .deepgram: "Deepgram Nova"
        case .elevenLabs: "ElevenLabs Scribe"
        case .geminiAudioChat: String(localized: "Gemini 音频聊天", bundle: voxlineLocalizationBundle)
        case .qwenDashScope: String(localized: "百炼原生转写", bundle: voxlineLocalizationBundle)
        }
    }
}

/// Frozen destination; authentication belongs to the current device.
public struct CloudTranscriptionConfiguration: Codable, Equatable, Sendable {
    public let serviceID: UUID
    public let baseURL: URL
    public let protocolKind: CloudTranscriptionProtocol

    public init(serviceID: UUID, baseURL: URL, protocolKind: CloudTranscriptionProtocol = .audioTranscriptions) {
        self.serviceID = serviceID
        self.baseURL = baseURL
        self.protocolKind = protocolKind
    }

    // Validate URL shape only; accept any OpenAI-compatible endpoint and model ID without hardcoded provider allowlists.
    public func validate() throws {
        guard ["http", "https"].contains(baseURL.scheme?.lowercased()),
              baseURL.host?.isEmpty == false, baseURL.user == nil, baseURL.password == nil,
              baseURL.fragment == nil else { throw CloudTranscriptionError.invalidConfiguration }
    }
}

public enum CloudTranscriptionError: Error, LocalizedError, Equatable, TranscriptionBlockingError {
    case invalidConfiguration, invalidResponse, uploadTooLarge, emptyAudio, audioChunkTooLong
    case incompleteResponse(String)
    case unconfiguredService, changedEndpoint
    case http(status: Int, requestID: String?)

    public var blocksTranscription: Bool {
        switch self {
        case .unconfiguredService, .changedEndpoint, .invalidConfiguration: true
        case .http(let status, _): [401, 403, 429, 503].contains(status)
        default: false
        }
    }
    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration: String(localized: "云端转写地址或任务配置无效。", bundle: voxlineLocalizationBundle)
        case .invalidResponse: String(localized: "转写服务返回的文本或时间戳无效。", bundle: voxlineLocalizationBundle)
        case .uploadTooLarge: String(localized: "转写音频超过当前服务的上传限制。", bundle: voxlineLocalizationBundle)
        case .audioChunkTooLong: String(localized: "语音块不能超过 20 秒。", bundle: voxlineLocalizationBundle)
        case .incompleteResponse(let reason): String(localized: "转写响应未完整结束（\(reason)）。", bundle: voxlineLocalizationBundle)
        case .emptyAudio: String(localized: "待上传音频为空。", bundle: voxlineLocalizationBundle)
        case .unconfiguredService: String(localized: "本设备未配置任务所用的转写服务。", bundle: voxlineLocalizationBundle)
        case .changedEndpoint: String(localized: "转写服务地址已改变，请重新绑定任务。", bundle: voxlineLocalizationBundle)
        case .http(let status, let requestID):
            if let requestID {
                String(localized: "转写服务返回 HTTP \(status)（请求 \(requestID)）。", bundle: voxlineLocalizationBundle)
            } else { String(localized: "转写服务返回 HTTP \(status)。", bundle: voxlineLocalizationBundle) }
        }
    }
}
