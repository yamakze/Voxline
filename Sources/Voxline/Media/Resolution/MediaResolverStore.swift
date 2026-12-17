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
    public enum Origin: Sendable { case direct, bundled, override, custom }
    public let origin: Origin
    public var isEnabled: Bool
    public let script: String?
    fileprivate let settingsID: String
}

private struct MediaResolverStoreConfig: Codable {
    struct Script: Codable {
        let source: String
        let settingsID: String
    }
    var scripts: [String: Script] = [:]
    var disabled: Set<String> = []
    var plainSettings: [String: [String: String]] = [:]
}

@Observable @MainActor
public final class MediaResolverStore {
    public static let shared = MediaResolverStore()
    public private(set) var resolvers: [InstalledMediaResolver] = []
    public private(set) var errorMessage: String?
    private let file: URL
    private let runtime: JSResolverRuntime
    private let httpClient: any ResolverHTTPClient
    private let credentialVault: any MediaResolverCredentialVault
    private var config = MediaResolverStoreConfig()
    private var builtins: [InstalledMediaResolver] = []
    private var loading: Task<Void, Never>?

    public init(directory: URL? = nil,
                httpClient: any ResolverHTTPClient = URLSessionResolverHTTPClient(),
                credentialVault: any MediaResolverCredentialVault = KeychainMediaResolverCredentialVault()) {
        file = (directory ?? URL.applicationSupportDirectory.appending(path: "Voxline/MediaResolvers"))
            .appending(path: "config.json")
        self.httpClient = httpClient
        runtime = JSResolverRuntime(httpClient: httpClient)
        self.credentialVault = credentialVault
    }

    public func load() async {
        if let loading { return await loading.value }
        let task = Task {
            do {
                let file = file
                config = try await Task.detached {
                    guard FileManager.default.fileExists(atPath: file.path) else { return MediaResolverStoreConfig() }
                    return try JSONDecoder().decode(MediaResolverStoreConfig.self, from: Data(contentsOf: file))
                }.value
                let direct = BuiltinMediaResolvers.directManifest
                builtins = [.init(manifest: direct, origin: .direct, isEnabled: true, script: nil, settingsID: direct.id)]
                for definition in BuiltinMediaResolvers.builtInScripts {
                    let manifest = try await runtime.inspectManifest(script: definition.script)
                    builtins.append(.init(manifest: manifest, origin: .bundled, isEnabled: true,
                                          script: definition.script, settingsID: manifest.id))
                }
                var list = builtins
                for (id, entry) in config.scripts.sorted(by: { $0.key < $1.key }) {
                    do {
                        let manifest = try await runtime.inspectManifest(script: entry.source)
                        guard manifest.id == id, id != direct.id else { throw MediaResolverError.invalidManifest(id) }
                        list.removeAll { $0.id == id }
                        list.append(customResolver(manifest, entry))
                    } catch { errorMessage = "\(id) · \(error.localizedDescription)" }
                }
                resolvers = list.map { var item = $0; item.isEnabled = !config.disabled.contains(item.id); return item }
            } catch { errorMessage = error.localizedDescription }
        }
        loading = task
        await task.value
    }

    private func customResolver(_ manifest: MediaResolverManifest, _ entry: MediaResolverStoreConfig.Script) -> InstalledMediaResolver {
        .init(manifest: manifest, origin: builtins.contains { $0.id == manifest.id } ? .override : .custom,
              isEnabled: true, script: entry.source, settingsID: entry.settingsID)
    }

    public struct ScriptImport: Identifiable, Sendable {
        public var id: String { manifest.id }
        public let manifest: MediaResolverManifest
        public let replacing: InstalledMediaResolver?
        fileprivate let source: String
    }

    public func inspectImport(from url: URL) async throws -> ScriptImport {
        let source: String
        if url.isFileURL {
            source = try await Task.detached {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                return try String(contentsOf: url, encoding: .utf8)
            }.value
        } else {
            let response = try await httpClient.send(ResolverHTTPRequest(url: url, method: "GET"))
            guard (200..<300).contains(response.status) else { throw MediaResolverError.networkFailed("HTTP \(response.status)") }
            source = response.text
        }
        let manifest = try await runtime.inspectManifest(script: source)
        guard manifest.id != BuiltinMediaResolvers.directID else {
            throw MediaResolverError.invalidManifest(String(localized: "不能覆盖系统内置直链解析器 ID。", bundle: voxlineLocalizationBundle))
        }
        return ScriptImport(manifest: manifest, replacing: resolvers.first { $0.id == manifest.id }, source: source)
    }

    public func install(_ pending: ScriptImport) async throws {
        let id = pending.id
        guard pending.replacing == resolvers.first(where: { $0.id == id }) else { throw MediaResolverError.invalidManifest(id) }
        // Every installation gets fresh credentials. Bundled settings remain private to the bundled script.
        let entry = MediaResolverStoreConfig.Script(source: pending.source, settingsID: "custom:\(UUID())")
        try await replaceCustom(id: id, with: entry, resolver: customResolver(pending.manifest, entry))
    }

    public func removeCustom(id: String) async throws {
        guard config.scripts[id] != nil else { throw MediaResolverError.resolverNotFound(id) }
        try await replaceCustom(id: id, with: nil, resolver: builtins.first { $0.id == id })
    }

    private func replaceCustom(id: String, with entry: MediaResolverStoreConfig.Script?, resolver: InstalledMediaResolver?) async throws {
        let old = resolvers.first { $0.id == id && $0.settingsID != id }
        var next = config
        next.scripts[id] = entry
        next.disabled.remove(id)
        if let old { next.plainSettings[old.settingsID] = nil }
        try persist(next)
        resolvers.removeAll { $0.id == id }
        if let resolver { resolvers.append(resolver) }
        if let old {
            for field in old.manifest.settings where field.secret {
                try await credentialVault.write(nil, resolverID: old.settingsID, key: field.key)
            }
        }
    }

    public func setEnabled(_ enabled: Bool, id: String) throws {
        guard let index = resolvers.firstIndex(where: { $0.id == id }) else { throw MediaResolverError.resolverNotFound(id) }
        var next = config
        if enabled { next.disabled.remove(id) } else { next.disabled.insert(id) }
        try persist(next)
        resolvers[index].isEnabled = enabled
    }

    public func settingsValues(for id: String) async throws -> [String: String] {
        guard let resolver = resolvers.first(where: { $0.id == id }) else { throw MediaResolverError.resolverNotFound(id) }
        var values: [String: String] = [:]
        let plain = config.plainSettings[resolver.settingsID] ?? [:]
        for field in resolver.manifest.settings {
            if field.secret {
                if let secret = try await credentialVault.read(resolverID: resolver.settingsID, key: field.key) {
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
        var plain: [String: String] = [:]
        for field in resolver.manifest.settings {
            let trimmed = values[field.key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if field.secret {
                try await credentialVault.write(trimmed.isEmpty ? nil : trimmed, resolverID: resolver.settingsID, key: field.key)
            } else if !trimmed.isEmpty {
                plain[field.key] = trimmed
            }
        }
        var next = config
        next.plainSettings[resolver.settingsID] = plain.isEmpty ? nil : plain
        try persist(next)
    }

    public func matchingResolvers(for url: URL) -> [InstalledMediaResolver] {
        resolvers
            .filter(\.isEnabled)
            .compactMap { resolver -> (InstalledMediaResolver, Int)? in
                guard resolver.origin != .direct,
                      let score = resolver.manifest.matchSpecificity(for: url) else { return nil }
                return (resolver, score)
            }
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                if (lhs.0.origin == .bundled) != (rhs.0.origin == .bundled) { return rhs.0.origin == .bundled }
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
            guard let target = resolvers.first(where: { $0.id == resolverID && $0.isEnabled }) else {
                throw MediaResolverError.resolverNotFound(resolverID)
            }
            return try await resolve(resolver: target, input: input)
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
            do { return try await resolve(resolver: resolver, input: input) }
            catch MediaResolverError.missingRequiredSetting { continue }
            catch is CancellationError { throw CancellationError() }
            catch { lastError = error }
        }

        if let direct = resolvers.first(where: { $0.origin == .direct && $0.isEnabled }) {
            do { return try await resolve(resolver: direct, input: input) }
            catch is CancellationError { throw CancellationError() }
            catch MediaResolverError.emptyResult { /* fall through to wildcards */ }
            catch { lastError = error }
        }

        for resolver in wildcards {
            do { return try await resolve(resolver: resolver, input: input) }
            catch MediaResolverError.missingRequiredSetting { continue }
            catch is CancellationError { throw CancellationError() }
            catch { lastError = error }
        }

        if let lastError { throw lastError }
        throw MediaResolverError.noMatchingResolver
    }

    private func resolve(resolver: InstalledMediaResolver, input: MediaResolverInput) async throws -> ResolvedMediaCollection {
        if resolver.origin == .direct {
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

    private func persist(_ next: MediaResolverStoreConfig) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        config = next
    }
}
