import Foundation
import Observation
import Security

public protocol MediaResolverCredentialVault: Sendable {
    func read(resolverID: String, key: String) async throws -> String?
    func write(_ value: String?, resolverID: String, key: String) async throws
}

public actor KeychainMediaResolverCredentialVault: MediaResolverCredentialVault {
    private let service: String
    public init(service: String = "dev.voxline.media-resolver") { self.service = service }

    private func account(resolverID: String, key: String) -> String { "\(resolverID)::\(key)" }

    public func read(resolverID: String, key: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(resolverID: resolverID, key: key),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let code = SecItemCopyMatching(query as CFDictionary, &result)
        if code == errSecItemNotFound { return nil }
        guard code == errSecSuccess else { throw MediaResolverError.keychainFailed(code) }
        guard let data = result as? Data, let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            return nil
        }
        return text
    }

    public func write(_ value: String?, resolverID: String, key: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(resolverID: resolverID, key: key)
        ]
        guard let value, !value.isEmpty else {
            let code = SecItemDelete(query as CFDictionary)
            guard code == errSecSuccess || code == errSecItemNotFound else {
                throw MediaResolverError.keychainFailed(code)
            }
            return
        }
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8)]
        let code = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if code == errSecItemNotFound {
            let added = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
            guard added == errSecSuccess else { throw MediaResolverError.keychainFailed(added) }
        } else if code != errSecSuccess {
            throw MediaResolverError.keychainFailed(code)
        }
    }
}

public struct InstalledMediaResolver: Identifiable, Equatable, Sendable {
    public var id: String { manifest.id }
    public let manifest: MediaResolverManifest
    public let isBuiltIn: Bool
    public let isOverridingBuiltIn: Bool
    public let isNativeDirect: Bool
    public let isEnabled: Bool
    public let sourceURL: URL?
    public let script: String?

    public init(manifest: MediaResolverManifest, isBuiltIn: Bool, isOverridingBuiltIn: Bool,
                isNativeDirect: Bool, isEnabled: Bool, sourceURL: URL?, script: String?) {
        self.manifest = manifest
        self.isBuiltIn = isBuiltIn
        self.isOverridingBuiltIn = isOverridingBuiltIn
        self.isNativeDirect = isNativeDirect
        self.isEnabled = isEnabled
        self.sourceURL = sourceURL
        self.script = script
    }
}

private struct MediaResolverStoreConfig: Codable {
    struct CustomEntry: Codable {
        let id: String
        let sourceURL: URL?
        let updatedAt: Date
    }
    var formatVersion = 1
    var enabledOverrides: [String: Bool] = [:]
    var plainSettings: [String: [String: String]] = [:]
    var customEntries: [CustomEntry] = []
}

/// Device-local registry of built-in and user-imported media URL resolvers.
@Observable @MainActor
public final class MediaResolverStore {
    public static let directoryPath = "Voxline/MediaResolvers"
    public static let shared = MediaResolverStore()

    public private(set) var resolvers: [InstalledMediaResolver] = []
    public private(set) var errorMessage: String?

    private let directory: URL?
    private let runtime: JSResolverRuntime
    private let httpClient: any ResolverHTTPClient
    private let credentialVault: any MediaResolverCredentialVault
    private var config = MediaResolverStoreConfig()
    private var builtInManifests: [(manifest: MediaResolverManifest, script: String)] = []

    public init(directory: URL? = nil,
                httpClient: any ResolverHTTPClient = URLSessionResolverHTTPClient(),
                credentialVault: any MediaResolverCredentialVault = KeychainMediaResolverCredentialVault()) {
        self.directory = directory
        self.httpClient = httpClient
        self.runtime = JSResolverRuntime(httpClient: httpClient)
        self.credentialVault = credentialVault
        loadBuiltIns()
        reload()
    }

    private func loadBuiltIns() {
        builtInManifests = BuiltinMediaResolvers.builtInScripts.compactMap { definition in
            guard let manifest = try? runtime.inspectManifest(script: definition.script) else { return nil }
            return (manifest, definition.script)
        }
    }

    public func reload() {
        errorMessage = nil
        do {
            let root = try baseDirectory()
            let configURL = root.appendingPathComponent("config.json")
            if FileManager.default.fileExists(atPath: configURL.path) {
                config = try JSONDecoder().decode(MediaResolverStoreConfig.self, from: Data(contentsOf: configURL))
            } else {
                config = MediaResolverStoreConfig()
            }
            rebuildResolverList(root: root)
        } catch {
            errorMessage = error.localizedDescription
            rebuildResolverList(root: nil)
        }
    }

    public func importScript(_ script: String, sourceURL: URL? = nil) throws -> MediaResolverManifest {
        let manifest = try runtime.inspectManifest(script: script)
        guard manifest.id != BuiltinMediaResolvers.directID else {
            throw MediaResolverError.invalidManifest(String(localized: "不能覆盖系统内置直链解析器 ID。", bundle: voxlineLocalizationBundle))
        }
        let root = try baseDirectory()
        let scriptsDir = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true)
        let target = scriptURL(in: root, id: manifest.id)
        try Data(script.utf8).write(to: target, options: .atomic)
        config.customEntries.removeAll { $0.id == manifest.id }
        config.customEntries.append(.init(id: manifest.id, sourceURL: sourceURL, updatedAt: Date()))
        config.enabledOverrides[manifest.id] = true
        try persistConfig(in: root)
        rebuildResolverList(root: root)
        return manifest
    }

    public func importFromURL(_ url: URL) async throws -> MediaResolverManifest {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw MediaResolverError.unsupportedScheme
        }
        let response = try await httpClient.send(ResolverHTTPRequest(url: url, method: "GET"))
        guard (200..<300).contains(response.status) else {
            throw MediaResolverError.networkFailed("HTTP \(response.status)")
        }
        return try importScript(response.text, sourceURL: response.url)
    }

    public func removeCustom(id: String) async throws {
        let root = try baseDirectory()
        let scriptFile = scriptURL(in: root, id: id)
        try? FileManager.default.removeItem(at: scriptFile)
        config.customEntries.removeAll { $0.id == id }
        let isBuiltIn = builtInManifests.contains { $0.manifest.id == id }
        if !isBuiltIn {
            if let existing = resolvers.first(where: { $0.id == id }) {
                for field in existing.manifest.settings where field.secret {
                    try await credentialVault.write(nil, resolverID: id, key: field.key)
                }
            }
            config.plainSettings.removeValue(forKey: id)
            config.enabledOverrides.removeValue(forKey: id)
        }
        try persistConfig(in: root)
        rebuildResolverList(root: root)
    }

    public func setEnabled(_ enabled: Bool, id: String) throws {
        let root = try baseDirectory()
        config.enabledOverrides[id] = enabled
        try persistConfig(in: root)
        rebuildResolverList(root: root)
    }

    public func settingsValues(for id: String) async throws -> [String: String] {
        guard let resolver = resolvers.first(where: { $0.id == id }) else { return [:] }
        var values: [String: String] = [:]
        let plain = config.plainSettings[id] ?? [:]
        for field in resolver.manifest.settings {
            if field.secret {
                if let secret = try await credentialVault.read(resolverID: id, key: field.key) {
                    values[field.key] = secret
                }
            } else if let saved = plain[field.key], !saved.isEmpty {
                values[field.key] = saved
            } else if let defaultValue = field.defaultValue {
                values[field.key] = defaultValue
            }
        }
        return values
    }

    public func saveSettings(_ values: [String: String], for id: String) async throws {
        guard let resolver = resolvers.first(where: { $0.id == id }) else {
            throw MediaResolverError.resolverNotFound(id)
        }
        let root = try baseDirectory()
        var plain: [String: String] = [:]
        for field in resolver.manifest.settings {
            let trimmed = values[field.key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if field.secret {
                try await credentialVault.write(trimmed.isEmpty ? nil : trimmed, resolverID: id, key: field.key)
            } else if !trimmed.isEmpty {
                plain[field.key] = trimmed
            }
        }
        if plain.isEmpty {
            config.plainSettings.removeValue(forKey: id)
        } else {
            config.plainSettings[id] = plain
        }
        try persistConfig(in: root)
    }

    public func matchingResolvers(for url: URL) -> [InstalledMediaResolver] {
        resolvers
            .filter(\.isEnabled)
            .compactMap { resolver -> (InstalledMediaResolver, Int)? in
                guard !resolver.isNativeDirect,
                      let score = resolver.manifest.matchSpecificity(for: url) else { return nil }
                return (resolver, score)
            }
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                if lhs.0.isBuiltIn != rhs.0.isBuiltIn { return !lhs.0.isBuiltIn }
                return lhs.0.id < rhs.0.id
            }
            .map(\.0)
    }

    public func resolve(url: URL, preferAudioOnly: Bool = false,
                        resolverID: String? = nil) async throws -> ResolvedMediaCollection {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else {
            throw MediaResolverError.invalidURL
        }
        let input = MediaResolverInput(url: url, preferAudioOnly: preferAudioOnly)

        if let resolverID {
            guard let target = resolvers.first(where: { $0.id == resolverID }) else {
                throw MediaResolverError.resolverNotFound(resolverID)
            }
            return try await run(resolver: target, input: input)
        }

        // Automatic routing order:
        // 1. Site-specific enabled JS resolvers (specificity >= 50)
        // 2. Native direct URL resolver (if enabled)
        // 3. Global wildcard JS resolvers (e.g. Remote Bridge) whose required settings are populated
        let matched = matchingResolvers(for: url)
        let siteSpecific = matched.filter { ($0.manifest.matchSpecificity(for: url) ?? 0) >= 50 }
        let wildcards = matched.filter { ($0.manifest.matchSpecificity(for: url) ?? 0) < 50 }

        var lastError: Error?
        for resolver in siteSpecific {
            if await !hasRequiredSettings(resolver) { continue }
            do { return try await run(resolver: resolver, input: input) }
            catch is CancellationError { throw CancellationError() }
            catch { lastError = error }
        }

        if let direct = resolvers.first(where: { $0.isNativeDirect && $0.isEnabled }) {
            do { return try await run(resolver: direct, input: input) }
            catch is CancellationError { throw CancellationError() }
            catch MediaResolverError.emptyResult { /* fall through to wildcards */ }
            catch { lastError = error }
        }

        for resolver in wildcards {
            if await !hasRequiredSettings(resolver) { continue }
            do { return try await run(resolver: resolver, input: input) }
            catch is CancellationError { throw CancellationError() }
            catch { lastError = error }
        }

        if let lastError { throw lastError }
        throw MediaResolverError.noMatchingResolver
    }

    private func hasRequiredSettings(_ resolver: InstalledMediaResolver) async -> Bool {
        let requiredFields = resolver.manifest.settings.filter(\.required)
        guard !requiredFields.isEmpty else { return true }
        guard let values = try? await settingsValues(for: resolver.id) else { return false }
        return requiredFields.allSatisfy { !(values[$0.key]?.isEmpty ?? true) }
    }

    private func run(resolver: InstalledMediaResolver, input: MediaResolverInput) async throws -> ResolvedMediaCollection {
        if resolver.isNativeDirect {
            return try await BuiltinMediaResolvers.resolveDirect(input: input, httpClient: httpClient)
        }
        guard let script = resolver.script else {
            throw MediaResolverError.resolverNotFound(resolver.id)
        }
        let values = try await settingsValues(for: resolver.id)
        for field in resolver.manifest.settings where field.required {
            guard let value = values[field.key], !value.isEmpty else {
                throw MediaResolverError.missingRequiredSetting(resolver: resolver.manifest.name, field: field.label)
            }
        }
        return try await runtime.resolve(script: script, input: input, settings: values)
    }

    private func rebuildResolverList(root: URL?) {
        var customMap: [String: (manifest: MediaResolverManifest, script: String, sourceURL: URL?)] = [:]
        if let root {
            for entry in config.customEntries {
                let file = scriptURL(in: root, id: entry.id)
                guard let script = try? String(contentsOf: file, encoding: .utf8),
                      let manifest = try? runtime.inspectManifest(script: script) else { continue }
                customMap[manifest.id] = (manifest, script, entry.sourceURL)
            }
        }

        var list: [InstalledMediaResolver] = [
            InstalledMediaResolver(
                manifest: BuiltinMediaResolvers.directManifest,
                isBuiltIn: true,
                isOverridingBuiltIn: false,
                isNativeDirect: true,
                isEnabled: config.enabledOverrides[BuiltinMediaResolvers.directID] ?? true,
                sourceURL: nil,
                script: nil
            )
        ]

        var consumedCustomIDs = Set<String>()
        for (manifest, script) in builtInManifests {
            if let override = customMap[manifest.id] {
                consumedCustomIDs.insert(manifest.id)
                list.append(InstalledMediaResolver(
                    manifest: override.manifest,
                    isBuiltIn: false,
                    isOverridingBuiltIn: true,
                    isNativeDirect: false,
                    isEnabled: config.enabledOverrides[manifest.id] ?? true,
                    sourceURL: override.sourceURL,
                    script: override.script
                ))
            } else {
                list.append(InstalledMediaResolver(
                    manifest: manifest,
                    isBuiltIn: true,
                    isOverridingBuiltIn: false,
                    isNativeDirect: false,
                    isEnabled: config.enabledOverrides[manifest.id] ?? true,
                    sourceURL: nil,
                    script: script
                ))
            }
        }

        for entry in config.customEntries where !consumedCustomIDs.contains(entry.id) {
            guard let custom = customMap[entry.id] else { continue }
            list.append(InstalledMediaResolver(
                manifest: custom.manifest,
                isBuiltIn: false,
                isOverridingBuiltIn: false,
                isNativeDirect: false,
                isEnabled: config.enabledOverrides[custom.manifest.id] ?? true,
                sourceURL: custom.sourceURL,
                script: custom.script
            ))
        }
        resolvers = list
    }

    private func baseDirectory() throws -> URL {
        if let directory { return directory }
        return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                           appropriateFor: nil, create: true)
            .appendingPathComponent(Self.directoryPath, isDirectory: true)
    }

    private func scriptURL(in root: URL, id: String) -> URL {
        let safe = id.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        return root.appendingPathComponent("scripts", isDirectory: true)
            .appendingPathComponent("\(safe).js")
    }

    private func persistConfig(in root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(config).write(to: root.appendingPathComponent("config.json"), options: .atomic)
    }
}
