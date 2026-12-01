import Foundation

/// Shared JSON metadata + Keychain credential persistence for service configuration stores.
enum ServiceConfigurationStorage {
    static func load<Config: Identifiable & Codable & Sendable>(
        from storageURL: URL,
        vault: any TranslationCredentialVault,
        validate: @Sendable (Config) throws -> Void = { _ in }
    ) async throws -> (services: [Config], presence: [UUID: Bool]) where Config.ID == UUID {
        let services: [Config] = try await Task.detached(priority: .utility) {
            let data: Data
            do {
                data = try Data(contentsOf: storageURL)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return []
            }
            let decoded = try JSONDecoder().decode([Config].self, from: data)
            guard Set(decoded.map(\.id)).count == decoded.count else {
                throw TranslationServiceError.duplicateService
            }
            return decoded
        }.value

        var presence: [UUID: Bool] = [:]
        for service in services {
            try validate(service)
            presence[service.id] = try await vault.contains(serviceID: service.id)
        }
        return (services, presence)
    }

    static func save<Config: Codable & Sendable>(
        _ updated: [Config],
        serviceID: UUID,
        apiKey: String,
        to storageURL: URL,
        vault: any TranslationCredentialVault
    ) async throws -> Bool {
        let previousKey = try await vault.read(serviceID: serviceID)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        try await vault.write(key.isEmpty ? nil : key, serviceID: serviceID)
        do {
            try await persist(updated, to: storageURL)
        } catch {
            let writeError = error
            do {
                try await vault.write(previousKey, serviceID: serviceID)
            } catch {
                throw TranslationServiceError.rollbackFailed(error.localizedDescription)
            }
            throw writeError
        }
        return !key.isEmpty
    }

    static func remove<Config: Codable & Sendable>(
        id: UUID,
        remaining: [Config],
        from storageURL: URL,
        vault: any TranslationCredentialVault
    ) async throws {
        let previousKey = try await vault.read(serviceID: id)
        try await vault.write(nil, serviceID: id)
        do {
            try await persist(remaining, to: storageURL)
        } catch {
            let writeError = error
            do {
                try await vault.write(previousKey, serviceID: id)
            } catch {
                throw TranslationServiceError.rollbackFailed(error.localizedDescription)
            }
            throw writeError
        }
    }

    private static func persist<Config: Codable & Sendable>(_ services: [Config], to storageURL: URL) async throws {
        try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(services).write(to: storageURL, options: .atomic)
        }.value
    }
}
