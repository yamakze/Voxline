import Foundation

public struct MediaIdentity: Codable, Equatable, Sendable {
    public let fileName: String
    public let byteCount: Int64
    public let fingerprint: String
    public let durationMilliseconds: Int64
    public let audioTrackID: Int32

    public init(fileName: String, byteCount: Int64, fingerprint: String, durationMilliseconds: Int64, audioTrackID: Int32) throws {
        self.fileName = fileName
        self.byteCount = byteCount
        self.fingerprint = fingerprint
        self.durationMilliseconds = durationMilliseconds
        self.audioTrackID = audioTrackID
        try validate()
    }

    public func validate() throws {
        guard !fileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !fileName.contains("/"), !fileName.contains("\\"), byteCount > 0, durationMilliseconds > 0,
              audioTrackID != 0, fingerprint.utf8.count == 64,
              fingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw DomainValidationError.invalidMediaIdentity
        }
    }

    public func matchesContent(of other: MediaIdentity) -> Bool {
        byteCount == other.byteCount && fingerprint == other.fingerprint &&
        abs(durationMilliseconds - other.durationMilliseconds) <= 2 && audioTrackID == other.audioTrackID
    }
}

public struct TranscriptionSettings: Codable, Equatable, Sendable {
    public enum Provider: String, Codable, Sendable { case whisperKit, openAICompatible, appleSpeech, tinyASR }
    public enum LanguageMode: String, Codable, Sendable { case automatic, specified }
    public static let maximumPromptBytes = 1_000
    public let provider: Provider
    public let modelID: String
    public let languageMode: LanguageMode
    public let languageCode: String?
    public let prompt: String?
    public let cloud: CloudTranscriptionConfiguration?

    public init(provider: Provider = .whisperKit, modelID: String,
                languageMode: LanguageMode = .automatic, languageCode: String? = nil,
                prompt: String? = nil, cloud: CloudTranscriptionConfiguration? = nil) {
        self.provider = provider
        self.modelID = modelID
        self.languageMode = languageMode
        self.languageCode = languageCode
        let trimmedPrompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.prompt = trimmedPrompt?.isEmpty == true ? nil : trimmedPrompt
        self.cloud = cloud
    }

    public static let tinyASRModelID = "TinyASR"
    public static let appleSpeechModelID = "SpeechTranscriber"
    public static let whisperKitBaseline = TranscriptionSettings(
        provider: .whisperKit, modelID: "openai_whisper-large-v3-v20240930_626MB", languageMode: .automatic)

    public func validate() throws {
        if let prompt {
            guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  prompt.utf8.count <= Self.maximumPromptBytes else {
                throw DomainValidationError.invalidTranscriptionPrompt
            }
        }
        switch provider {
        case .tinyASR:
            guard cloud == nil, prompt == nil, modelID == Self.tinyASRModelID, languageMode == .specified,
                  let languageCode, !languageCode.isEmpty, languageCode == languageCode.trimmingCharacters(in: .whitespacesAndNewlines)
            else { throw DomainValidationError.invalidSourceLanguage }
            return
        case .appleSpeech:
            guard cloud == nil, prompt == nil, modelID == Self.appleSpeechModelID, languageMode == .specified,
                  let languageCode, !languageCode.isEmpty,
                  languageCode == languageCode.trimmingCharacters(in: .whitespacesAndNewlines) else {
                throw DomainValidationError.invalidAppleSpeechSettings
            }
            return
        case .whisperKit:
            guard cloud == nil else { throw CloudTranscriptionError.invalidConfiguration }
        case .openAICompatible:
            guard let cloud else { throw CloudTranscriptionError.invalidConfiguration }
            try cloud.validate()
            if let languageCode {
                guard (cloud.protocolKind == .qwenDashScope ? (2...3).contains(languageCode.count) : languageCode.count == 2), languageCode.allSatisfy({ $0.isASCII && $0.isLetter }) else {
                    throw DomainValidationError.invalidSourceLanguage
                }
            }
        }
        guard !modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DomainValidationError.emptyModelID
        }
        switch languageMode {
        case .automatic:
            guard languageCode == nil else { throw DomainValidationError.invalidSourceLanguage }
        case .specified:
            guard let languageCode, !languageCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DomainValidationError.invalidSourceLanguage
            }
        }
    }
}

public enum TranslationMode: String, Codable, Equatable, Sendable {
    case translate, polish
}

public struct TranslationGlossaryEntry: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String { source }
    public var source: String
    public var target: String

    public init(source: String, target: String) {
        self.source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        self.target = target.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func validate() throws {
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DomainValidationError.invalidTranslationBrief
        }
    }
}

public struct TranslationBrief: Codable, Equatable, Sendable {
    public var synopsis: String
    public var styleNotes: String?
    public var glossary: [TranslationGlossaryEntry]

    public init(synopsis: String = "", styleNotes: String? = nil, glossary: [TranslationGlossaryEntry] = []) {
        self.synopsis = synopsis.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = styleNotes?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.styleNotes = notes?.isEmpty == true ? nil : notes
        self.glossary = glossary
    }

    public var isEmpty: Bool {
        synopsis.isEmpty && styleNotes == nil && glossary.isEmpty
    }

    public func validate() throws {
        guard synopsis.utf8.count <= 2_000,
              (styleNotes?.utf8.count ?? 0) <= 1_000,
              glossary.count <= 40 else {
            throw DomainValidationError.invalidTranslationBrief
        }
        var seen = Set<String>()
        for entry in glossary {
            try entry.validate()
            let key = entry.source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard seen.insert(key).inserted else { throw DomainValidationError.invalidTranslationBrief }
        }
    }
}

public struct TranslationSettings: Codable, Equatable, Sendable {
    public static let defaultBatchSize = 30
    public static let defaultSystemPrompt = "Translate the subtitles into targetLanguage in the user JSON. Keep spoken phrasing natural, concise enough to read within each cue's durationSec, consistent across neighboring lines and speakers, and faithful to any provided brief and glossary."

    public struct APIConfiguration: Codable, Equatable, Sendable {
        public let serviceID: UUID?
        public let baseURL: URL
        public let modelID: String
        public let systemPrompt: String
        public let useJSONObjectFormat: Bool
        public let enableContextBrief: Bool
        public let commonGlossary: [TranslationGlossaryEntry]?
    }

    public enum Engine: Codable, Equatable, Sendable {
        case openAICompatible(APIConfiguration)
        case appleTranslation(sourceLanguage: String)
    }

    public let engine: Engine
    public let targetLanguage: String
    public let batchSize: Int

    /// Frozen user terms outrank inferred terms. A manually saved media brief replaces this initial selection.
    public func initialBrief(generated: TranslationBrief? = nil) -> TranslationBrief? {
        guard let api else { return nil }
        let common = api.commonGlossary ?? []
        guard !common.isEmpty else { return generated }
        var result = generated ?? TranslationBrief()
        let reserved = Set(common.map { $0.source.lowercased() })
        result.glossary = common + result.glossary.filter { !reserved.contains($0.source.lowercased()) }.prefix(40 - common.count)
        return result
    }

    public var supportsRevision: Bool { api != nil }

    public var api: APIConfiguration? {
        if case .openAICompatible(let configuration) = engine { return configuration }
        return nil
    }

    public init(baseURL: URL, modelID: String, targetLanguage: String, serviceID: UUID? = nil,
                batchSize: Int = Self.defaultBatchSize, systemPrompt: String = Self.defaultSystemPrompt,
                useJSONObjectFormat: Bool = false, enableContextBrief: Bool = false,
                commonGlossary: [TranslationGlossaryEntry] = []) throws {
        engine = .openAICompatible(APIConfiguration(serviceID: serviceID, baseURL: baseURL,
                                                    modelID: modelID, systemPrompt: systemPrompt,
                                                    useJSONObjectFormat: useJSONObjectFormat,
                                                    enableContextBrief: enableContextBrief,
                                                    commonGlossary: commonGlossary.isEmpty ? nil : commonGlossary))
        self.targetLanguage = targetLanguage
        self.batchSize = batchSize
        try validate()
    }

    public init(appleSourceLanguage: String, targetLanguage: String, batchSize: Int = Self.defaultBatchSize) throws {
        engine = .appleTranslation(sourceLanguage: appleSourceLanguage)
        self.targetLanguage = targetLanguage
        self.batchSize = batchSize
        try validate()
    }

    public func validate() throws {
        guard batchSize > 0 else { throw DomainValidationError.invalidTranslationBatchSize }
        guard !targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DomainValidationError.invalidTranslationSettings
        }
        switch engine {
        case .appleTranslation(let sourceLanguage):
            guard !sourceLanguage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DomainValidationError.invalidSourceLanguage
            }
        case .openAICompatible(let api):
            if let terms = api.commonGlossary { try TranslationBrief(glossary: terms).validate() }
            guard !api.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DomainValidationError.emptyTranslationSystemPrompt
            }
            guard let parts = URLComponents(url: api.baseURL, resolvingAgainstBaseURL: false),
                  parts.scheme == "https" || parts.scheme == "http", let host = parts.host, !host.isEmpty,
                  parts.user == nil, parts.password == nil, parts.fragment == nil,
                  !api.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DomainValidationError.invalidTranslationSettings
            }
        }
    }
}

public enum DomainValidationError: Error, LocalizedError, Equatable {
    case unsupportedVersion(Int)
    case invalidMediaIdentity
    case emptyModelID
    case invalidSourceLanguage
    case invalidTranscriptionPrompt
    case invalidAppleSpeechSettings
    case invalidTranslationSettings
    case invalidTranslationBatchSize
    case emptyTranslationSystemPrompt
    case invalidTranslationBrief
    case invalidCue(UUID)
    case invalidTranslation(UUID)
    case sourceRevisionOverflow(UUID)
    case duplicateCue(UUID)
    case unorderedCue(UUID)
    case cueOutsideMedia(UUID)
    case differentMedia

    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version): String(localized: "不支持项目格式版本 \(version)，请使用兼容版本的 Voxline。", bundle: voxlineLocalizationBundle)
        case .invalidMediaIdentity: String(localized: "媒体文件信息无效。", bundle: voxlineLocalizationBundle)
        case .emptyModelID: String(localized: "转写模型不能为空。", bundle: voxlineLocalizationBundle)
        case .invalidAppleSpeechSettings: String(localized: "Apple 转写配置无效，请重新选择原文语言。", bundle: voxlineLocalizationBundle)
        case .invalidSourceLanguage: String(localized: "请选择自动识别或明确的原文语言。", bundle: voxlineLocalizationBundle)
        case .invalidTranscriptionPrompt: String(localized: "转写提示词不能超过 1000 字节。", bundle: voxlineLocalizationBundle)
        case .invalidTranslationBatchSize: String(localized: "每批字幕数量必须是正整数。", bundle: voxlineLocalizationBundle)
        case .emptyTranslationSystemPrompt: String(localized: "系统提示词不能为空。", bundle: voxlineLocalizationBundle)
        case .invalidTranslationBrief: String(localized: "术语表包含空条目或重复原文。", bundle: voxlineLocalizationBundle)
        case .invalidTranslationSettings: String(localized: "翻译设置无效。请检查服务地址与模型。", bundle: voxlineLocalizationBundle)
        case .invalidCue: String(localized: "字幕包含空白原文、无效时间或无效原文版本。", bundle: voxlineLocalizationBundle)
        case .invalidTranslation: String(localized: "译文内容、原文版本或错误原因无效。", bundle: voxlineLocalizationBundle)
        case .sourceRevisionOverflow: String(localized: "原文版本已达到上限，无法继续修改。", bundle: voxlineLocalizationBundle)
        case .duplicateCue: String(localized: "项目包含重复的字幕 ID。", bundle: voxlineLocalizationBundle)
        case .unorderedCue: String(localized: "字幕开始时间顺序错误。", bundle: voxlineLocalizationBundle)
        case .cueOutsideMedia: String(localized: "字幕时间超出媒体范围。", bundle: voxlineLocalizationBundle)
        case .differentMedia: String(localized: "媒体文件已更改，请重新关联。", bundle: voxlineLocalizationBundle)
        }
    }
}
