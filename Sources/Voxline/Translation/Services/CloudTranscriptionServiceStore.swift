import Foundation
import VoxlineCore

public struct CloudTranscriptionServiceConfig: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var baseURL: URL
    public var modelID: String
    public var protocolKind: CloudTranscriptionProtocol

    public init(id: UUID = UUID(), name: String, baseURL: URL, modelID: String = "whisper-1", protocolKind: CloudTranscriptionProtocol = .audioTranscriptions) {
        self.id = id; self.name = name; self.baseURL = baseURL; self.modelID = modelID; self.protocolKind = protocolKind
    }

    public func settings(languageCode: String? = nil, prompt: String? = nil) throws -> TranscriptionSettings {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TranslationServiceError.emptyName }
        let settings = TranscriptionSettings(provider: .openAICompatible, modelID: modelID,
            languageMode: languageCode == nil ? .automatic : .specified, languageCode: languageCode, prompt: prompt,
            cloud: .init(serviceID: id, baseURL: baseURL, protocolKind: protocolKind))
        try settings.validate()
        return settings
    }
}

@MainActor
public final class CloudTranscriptionServiceStore: ServiceStore<CloudTranscriptionServiceConfig> {
    public static let shared = CloudTranscriptionServiceStore()

    init(storageURL: URL? = nil, vault: any TranslationCredentialVault = KeychainTranslationCredentialVault(service: "dev.voxline.transcription"), autoLoad: Bool = true) {
        super.init(storageURL: storageURL ?? URL.applicationSupportDirectory.appendingPathComponent("Voxline/TranscriptionServices.json"),
                   vault: vault, autoLoad: autoLoad, unknownService: CloudTranscriptionError.unconfiguredService,
                   validate: { _ = try $0.settings() },
                   loadError: { String(localized: "转写服务读取失败：\($0.localizedDescription)", bundle: voxlineLocalizationBundle) })
    }

    // Rewrite only the service file. Credentials are keyed by the unchanged service UUID.
    nonisolated override class func migratedConfiguration(_ data: Data) throws -> Data? {
        guard data.range(of: Data("qwenAudioChat".utf8)) != nil,
              var services = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        var changed = false
        for index in services.indices where services[index]["protocolKind"] as? String == "qwenAudioChat" {
            guard let address = services[index]["baseURL"] as? String,
                  var url = URLComponents(string: address) else { throw CloudTranscriptionError.invalidConfiguration }
            let oldPath = "/compatible-mode/v1"
            if url.path.hasSuffix(oldPath + "/") { url.path.removeLast() }
            if url.path.hasSuffix(oldPath) {
                url.path = String(url.path.dropLast(oldPath.count)) + "/api/v1"
                services[index]["baseURL"] = url.string
            }
            services[index]["protocolKind"] = CloudTranscriptionProtocol.qwenDashScope.rawValue
            changed = true
        }
        return changed ? try JSONSerialization.data(withJSONObject: services, options: [.sortedKeys]) : nil
    }

    public func apiKey(for settings: TranscriptionSettings) async throws -> String {
        try settings.validate()
        guard let cloud = settings.cloud else { throw CloudTranscriptionError.invalidConfiguration }
        return try await credential(for: cloud.serviceID) { service in
            guard service.baseURL == cloud.baseURL, service.protocolKind == cloud.protocolKind else {
                throw CloudTranscriptionError.changedEndpoint
            }
        }
    }
}
