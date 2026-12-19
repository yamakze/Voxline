import Foundation
import Observation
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

    public func settings(languageCode: String? = nil) throws -> TranscriptionSettings {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TranslationServiceError.emptyName }
        let settings = TranscriptionSettings(provider: .openAICompatible, modelID: modelID,
            languageMode: languageCode == nil ? .automatic : .specified, languageCode: languageCode,
            cloud: .init(serviceID: id, baseURL: baseURL, protocolKind: protocolKind))
        try settings.validate()
        return settings
    }
}

@Observable @MainActor
public final class CloudTranscriptionServiceStore {
    public static let shared = CloudTranscriptionServiceStore()
    public private(set) var services: [CloudTranscriptionServiceConfig] = []
    public private(set) var credentialPresence: [UUID: Bool] = [:]
    public private(set) var isLoading = false
    public private(set) var isSaving = false
    public private(set) var errorMessage: String?
    private let storageURL: URL
    @ObservationIgnored private var credentialRevision = UUID()
    private let vault: any TranslationCredentialVault
    private var initialLoad: Task<Void, Never>?

    init(storageURL: URL? = nil, vault: any TranslationCredentialVault = KeychainTranslationCredentialVault(service: "dev.voxline.transcription"), autoLoad: Bool = true) {
        self.storageURL = storageURL ?? URL.applicationSupportDirectory.appendingPathComponent("Voxline/TranscriptionServices.json")
        self.vault = vault
        if autoLoad { initialLoad = Task { await self.load() } }
    }

    public func load() async {
        guard !isLoading, !isSaving else { errorMessage = TranslationServiceError.busy.localizedDescription; return }
        credentialRevision = UUID()
        isLoading = true
        defer { isLoading = false }
        do {
            let loaded: (services: [CloudTranscriptionServiceConfig], presence: [UUID: Bool]) =
                try await ServiceConfigurationStorage.load(from: storageURL, vault: vault) { service in
                    _ = try service.settings()
                }
            services = loaded.services
            credentialPresence = loaded.presence
            errorMessage = nil
        } catch { errorMessage = String(localized: "转写服务读取失败：\(error.localizedDescription)", bundle: voxlineLocalizationBundle) }
    }

    public func addOrUpdate(_ service: CloudTranscriptionServiceConfig, apiKey: String) async throws {
        guard !isLoading, !isSaving else { throw TranslationServiceError.busy }
        _ = try service.settings()
        credentialRevision = UUID()
        isSaving = true
        defer { isSaving = false }
        var updated = services
        if let index = updated.firstIndex(where: { $0.id == service.id }) { updated[index] = service }
        else { updated.append(service) }
        let hasCredential: Bool
        do {
            hasCredential = try await ServiceConfigurationStorage.save(updated, serviceID: service.id, apiKey: apiKey, to: storageURL, vault: vault)
        } catch {
            if case .rollbackFailed = error as? TranslationServiceError {
                errorMessage = error.localizedDescription
            }
            throw error
        }
        services = updated
        credentialPresence[service.id] = hasCredential
        errorMessage = nil
    }

    public func remove(id: UUID) async throws {
        guard !isLoading, !isSaving else { throw TranslationServiceError.busy }
        guard services.contains(where: { $0.id == id }) else { throw CloudTranscriptionError.unconfiguredService }
        credentialRevision = UUID()
        isSaving = true
        defer { isSaving = false }
        let updated = services.filter { $0.id != id }
        do {
            try await ServiceConfigurationStorage.remove(id: id, remaining: updated, from: storageURL, vault: vault)
        } catch {
            if case .rollbackFailed = error as? TranslationServiceError {
                errorMessage = error.localizedDescription
            }
            throw error
        }
        services = updated; credentialPresence[id] = nil; errorMessage = nil
    }

    public func apiKey(for settings: TranscriptionSettings) async throws -> String {
        try settings.validate()
        guard let cloud = settings.cloud else { throw CloudTranscriptionError.invalidConfiguration }
        await initialLoad?.value
        guard !isLoading, !isSaving else { throw TranslationServiceError.busy }
        guard errorMessage == nil else { throw TranslationServiceError.configurationUnavailable }
        guard let service = services.first(where: { $0.id == cloud.serviceID }) else { throw CloudTranscriptionError.unconfiguredService }
        guard service.baseURL == cloud.baseURL && service.protocolKind == cloud.protocolKind else { throw CloudTranscriptionError.changedEndpoint }
        let revision = credentialRevision
        let key = try await CloudRequestScope.read(vault, serviceID: cloud.serviceID, revision: revision)
        guard revision == credentialRevision else { throw TranslationServiceError.busy }
        // Actor reentrancy must not attach an old credential to a newly changed destination.
        guard !isLoading, !isSaving else { throw TranslationServiceError.busy }
        guard let current = services.first(where: { $0.id == cloud.serviceID }), current.baseURL == cloud.baseURL, current.protocolKind == cloud.protocolKind else { throw CloudTranscriptionError.changedEndpoint }
        guard errorMessage == nil else { throw TranslationServiceError.configurationUnavailable }
        return key ?? ""
    }

    public func editingAPIKey(serviceID: UUID) async throws -> String {
        guard let service = services.first(where: { $0.id == serviceID }) else { throw CloudTranscriptionError.unconfiguredService }
        return try await apiKey(for: service.settings())
    }
}
