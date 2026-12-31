import Foundation
import VoxlineCore

/// Persisted service metadata. Credentials are exclusively stored in Keychain.
public struct TranslationServiceConfig: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var baseURL: URL
    public var modelID: String
    public var batchSize: Int
    public var systemPrompt: String
    public var useJSONObjectFormat: Bool
    public var enableContextBrief: Bool

    public init(id: UUID = UUID(), name: String, baseURL: URL, modelID: String,
                batchSize: Int = TranslationSettings.defaultBatchSize,
                systemPrompt: String = TranslationSettings.defaultSystemPrompt,
                useJSONObjectFormat: Bool = false, enableContextBrief: Bool = false) {
        self.id = id; self.name = name; self.baseURL = baseURL; self.modelID = modelID
        self.batchSize = batchSize; self.systemPrompt = systemPrompt
        self.useJSONObjectFormat = useJSONObjectFormat
        self.enableContextBrief = enableContextBrief
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, baseURL, modelID, batchSize, systemPrompt, useJSONObjectFormat, enableContextBrief
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        baseURL = try values.decode(URL.self, forKey: .baseURL)
        modelID = try values.decode(String.self, forKey: .modelID)
        batchSize = try values.decode(Int.self, forKey: .batchSize)
        systemPrompt = try values.decode(String.self, forKey: .systemPrompt)
        useJSONObjectFormat = try values.decodeIfPresent(Bool.self, forKey: .useJSONObjectFormat) ?? false
        enableContextBrief = try values.decodeIfPresent(Bool.self, forKey: .enableContextBrief) ?? false
    }

    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TranslationServiceError.emptyName }
        _ = try TranslationSettings(baseURL: baseURL, modelID: modelID, targetLanguage: "zh-Hans", serviceID: id,
                                    batchSize: batchSize, systemPrompt: systemPrompt,
                                    useJSONObjectFormat: useJSONObjectFormat, enableContextBrief: enableContextBrief)
    }
}

public enum TranslationServiceError: Error, LocalizedError, Equatable, TranscriptionBlockingError {
    case emptyName, invalidBaseURL, busy, unknownService, changedEndpoint, duplicateService, configurationUnavailable, rollbackFailed(String)
    public var blocksTranscription: Bool { true }
    public var errorDescription: String? {
        switch self {
        case .emptyName: String(localized: "服务名称不能为空。", bundle: voxlineLocalizationBundle)
        case .invalidBaseURL: String(localized: "请输入有效的 HTTP 或 HTTPS 服务地址。", bundle: voxlineLocalizationBundle)
        case .busy: String(localized: "服务配置正在读取或保存，请稍后再试。", bundle: voxlineLocalizationBundle)
        case .unknownService: String(localized: "本次任务引用的翻译服务未在此设备配置，请配置本次服务或将任务绑定到已有服务。", bundle: voxlineLocalizationBundle)
        case .changedEndpoint: String(localized: "服务地址与任务参数不同，请调整任务翻译参数或恢复服务地址。", bundle: voxlineLocalizationBundle)
        case .duplicateService: String(localized: "服务配置包含重复 ID，未加载损坏配置。", bundle: voxlineLocalizationBundle)
        case .configurationUnavailable: String(localized: "服务配置读取失败，请重新读取或保存有效配置后再处理。", bundle: voxlineLocalizationBundle)
        case .rollbackFailed(let reason): String(localized: "配置未保存，旧密钥恢复也失败：\(reason)。请重新配置密钥。", bundle: voxlineLocalizationBundle)
        }
    }
}

@MainActor
public final class TranslationServiceStore: ServiceStore<TranslationServiceConfig> {
    public static let shared = TranslationServiceStore()
    private var isTesting = false

    init(storageURL: URL? = nil, vault: any TranslationCredentialVault = KeychainTranslationCredentialVault(), autoLoad: Bool = true) {
        super.init(storageURL: storageURL ?? URL.applicationSupportDirectory.appendingPathComponent("Voxline/TranslationServices.json"),
                   vault: vault, autoLoad: autoLoad, unknownService: TranslationServiceError.unknownService,
                   validate: { try $0.validate() },
                   loadError: { String(localized: "服务配置读取失败：\($0.localizedDescription)", bundle: voxlineLocalizationBundle) })
    }

    public func apiKey(for settings: TranslationSettings) async throws -> String {
        guard let api = settings.api else { throw DomainValidationError.invalidTranslationSettings }
        return try await credential(for: api.serviceID) { service in
            guard service.baseURL == api.baseURL else { throw TranslationServiceError.changedEndpoint }
        }
    }

    public func testConnection(service: TranslationServiceConfig, apiKey: String) async throws -> String {
        guard !isTesting else { throw TranslationServiceError.busy }
        isTesting = true
        defer { isTesting = false }
        let settings = try TranslationSettings(baseURL: service.baseURL, modelID: service.modelID, targetLanguage: "zh-Hans",
                                               serviceID: service.id, batchSize: service.batchSize, systemPrompt: service.systemPrompt,
                                               useJSONObjectFormat: service.useJSONObjectFormat, enableContextBrief: service.enableContextBrief)
        let cue = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 1000, sourceText: "Connection check.")
        let input = try SubtitleTranslationRequest(inputs: [.init(cue)], cues: [cue])
        _ = try await OpenAICompatibleTranslationClient().translate(settings: settings, apiKey: apiKey, request: input)
        return String(localized: "模型 \(service.modelID) 的聊天接口可用", bundle: voxlineLocalizationBundle)
    }
}
