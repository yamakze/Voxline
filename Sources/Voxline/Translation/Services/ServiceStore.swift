import Foundation
import Observation

/// Each service family owns its metadata file, Keychain namespace and credential revision.
@Observable @MainActor
public class ServiceStore<Config: Identifiable & Codable & Sendable> where Config.ID == UUID {
    public private(set) var services: [Config] = []
    public private(set) var credentialPresence: [UUID: Bool] = [:]
    public private(set) var isLoading = false
    public private(set) var isSaving = false
    public private(set) var errorMessage: String?
    private let storageURL: URL
    private let vault: any TranslationCredentialVault
    private let unknownService: any Error
    private let validate: (Config) throws -> Void
    private let loadError: (Error) -> String
    @ObservationIgnored private var credentialRevision = UUID()
    @ObservationIgnored private var initialLoad: Task<Void, Never>?

    init(storageURL: URL, vault: any TranslationCredentialVault, autoLoad: Bool, unknownService: any Error,
         validate: @escaping (Config) throws -> Void, loadError: @escaping (Error) -> String) {
        self.storageURL = storageURL
        self.vault = vault
        self.unknownService = unknownService
        self.validate = validate
        self.loadError = loadError
        if autoLoad { initialLoad = Task { await self.load() } }
    }

    nonisolated class func migratedConfiguration(_ data: Data) throws -> Data? { nil }

    public func load() async {
        guard !isLoading, !isSaving else { errorMessage = TranslationServiceError.busy.localizedDescription; return }
        credentialRevision = UUID()
        isLoading = true
        defer { isLoading = false }
        do {
            let (loaded, migration): ([Config], Data?) = try await Task.detached(priority: .utility) { [storageURL] in
                let data: Data
                do {
                    data = try Data(contentsOf: storageURL)
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                    return ([], nil)
                }
                let migration = try Self.migratedConfiguration(data)
                let decoded = try JSONDecoder().decode([Config].self, from: migration ?? data)
                guard Set(decoded.map(\.id)).count == decoded.count else {
                    throw TranslationServiceError.duplicateService
                }
                return (decoded, migration)
            }.value
            var presence: [UUID: Bool] = [:]
            for service in loaded {
                try validate(service)
                presence[service.id] = try await vault.contains(serviceID: service.id)
            }
            if let migration { try migration.write(to: storageURL, options: .atomic) }
            services = loaded
            credentialPresence = presence
            errorMessage = nil
        } catch { errorMessage = loadError(error) }
    }

    public func addOrUpdate(_ service: Config, apiKey: String) async throws {
        guard !isLoading, !isSaving else { throw TranslationServiceError.busy }
        try validate(service)
        var updated = services
        if let index = updated.firstIndex(where: { $0.id == service.id }) { updated[index] = service }
        else { updated.append(service) }
        try await save(updated, id: service.id, apiKey: apiKey)
    }

    public func remove(id: UUID) async throws {
        guard !isLoading, !isSaving else { throw TranslationServiceError.busy }
        guard let index = services.firstIndex(where: { $0.id == id }) else { throw unknownService }
        var updated = services
        updated.remove(at: index)
        try await save(updated, id: id, apiKey: nil)
    }

    private func save(_ updated: [Config], id: UUID, apiKey: String?) async throws {
        credentialRevision = UUID()
        isSaving = true
        defer { isSaving = false }
        let previousKey = try await vault.read(serviceID: id)
        let key = (apiKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        try await vault.write(key.isEmpty ? nil : key, serviceID: id)
        do {
            try await Task.detached(priority: .utility) { [storageURL] in
                try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(updated).write(to: storageURL, options: .atomic)
            }.value
        } catch {
            let writeError = error
            do {
                try await vault.write(previousKey, serviceID: id)
            } catch {
                let failure = TranslationServiceError.rollbackFailed(error.localizedDescription)
                errorMessage = failure.localizedDescription
                throw failure
            }
            throw writeError
        }
        services = updated
        credentialPresence[id] = apiKey == nil ? nil : !key.isEmpty
        errorMessage = nil
    }

    public func editingAPIKey(serviceID: UUID) async throws -> String {
        try await credential(for: serviceID) { _ in }
    }

    func credential(for id: UUID?, checkingEndpoint: (Config) throws -> Void) async throws -> String {
        await initialLoad?.value
        guard !isLoading, !isSaving else { throw TranslationServiceError.busy }
        guard errorMessage == nil else { throw TranslationServiceError.configurationUnavailable }
        guard let id, let service = services.first(where: { $0.id == id }) else { throw unknownService }
        try checkingEndpoint(service)
        let revision = credentialRevision
        let key = try await CloudRequestScope.read(vault, serviceID: id, revision: revision)
        // Every operation that can change the destination invalidates the revision before awaiting.
        guard revision == credentialRevision else { throw TranslationServiceError.busy }
        guard errorMessage == nil else { throw TranslationServiceError.configurationUnavailable }
        if credentialPresence[id] != (key != nil) { credentialPresence[id] = key != nil }
        return key ?? ""
    }
}
