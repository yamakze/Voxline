import Foundation
import Observation
import VoxlineCore
import VoxlineWorkflow

/// Per-device files merge by field for a single active sync library; cross-library switch state machines are intentionally omitted.
@Observable @MainActor
final class PreferenceSync {
    enum Domain {
        case glossaries
        case proofreading(AppearanceManager)

        var directory: String {
            switch self {
            case .glossaries: "Glossaries"
            case .proofreading: "Proofreading"
            }
        }
    }

    static let proofreading = PreferenceSync(defaults: .standard, domain: .proofreading(.shared))
    private let domain: Domain
    private let defaults: UserDefaults
    private var folder: URL?
    private var repository: UUID?
    private(set) var enabled = false
    private(set) var errorMessage: String?
    private(set) var revision = 0
    private var work: Task<Void, Never>?
    private var requested = false

    init(defaults: UserDefaults, domain: Domain) {
        self.defaults = defaults
        self.domain = domain
    }

    func localChange() {
        revision += 1
        scheduleSync()
    }

    private var toggleKey: String { "voxline.sync." + domain.directory + "." }

    func connect(folder: URL?, repository: UUID?) {
        if self.repository != repository || self.folder != folder {
            work?.cancel()
            work = nil
            self.folder = folder
            self.repository = repository
            enabled = repository.map { defaults.bool(forKey: toggleKey + $0.uuidString) } ?? false
            errorMessage = nil
        }
        scheduleSync()
    }

    func setEnabled(_ value: Bool) {
        guard let repository else { return }
        defaults.set(value, forKey: toggleKey + repository.uuidString)
        enabled = value
        if value { scheduleSync() }
        else { work?.cancel(); work = nil; errorMessage = nil }
    }

    private struct Field: Codable, Equatable, Sendable {
        let source: String
        let target: String?
        let counter: Int
        let device: UUID
    }

    private typealias Records = [String: [String: Field]]

    private func scheduleSync() {
        guard enabled, let folder, let repository else { return }
        requested = true
        guard work == nil else { return }
        work = Task {
            defer { if !Task.isCancelled { work = nil } }
            while requested && !Task.isCancelled {
                requested = false
                let stamp = revision
                do {
                    let key = toggleKey + "revisions." + repository.uuidString
                    let baseline = try defaults.data(forKey: key).map { try JSONDecoder().decode(Records.self, from: $0) } ?? [:]
                    let deviceKey = "voxline.sync.writer"
                    let device = defaults.string(forKey: deviceKey).flatMap(UUID.init(uuidString:)) ?? UUID()
                    defaults.set(device.uuidString, forKey: deviceKey)
                    var local = baseline
                    var values: [String: [String: String]] = [:]
                    switch domain {
                    case .glossaries:
                        let prefix = CommonGlossaryStore.prefix
                        for name in defaults.dictionaryRepresentation().keys where name.hasPrefix(prefix) {
                            let lang = String(name.dropFirst(prefix.count))
                            let entries = try CommonGlossaryStore.terms(for: lang, defaults: defaults)
                            values[lang] = Dictionary(uniqueKeysWithValues: entries.map { ($0.source, $0.target) })
                        }
                    case .proofreading(let theme):
                        values["style"] = theme.proofreadingStyle
                    }
                    for group in Set(values.keys).union(local.keys) {
                        let current = Dictionary(uniqueKeysWithValues: values[group, default: [:]].map { ($0.key.lowercased(), $0) })
                        for id in Set(current.keys).union(local[group, default: [:]].keys) {
                            let previous = baseline[group]?[id]
                            let value = current[id]
                            guard previous?.target != value?.value || (value != nil && previous?.source != value?.key) else { continue }
                            local[group, default: [:]][id] = Field(source: value?.key ?? previous?.source ?? id,
                                target: value?.value, counter: (previous?.counter ?? 0) + 1, device: device)
                        }
                    }
                    let merged = try await Self.exchange(local, in: folder, directoryName: domain.directory,
                                                         adoptingStyle: baseline.isEmpty && domain.directory == "Proofreading", device: device)
                    if Task.isCancelled || revision != stamp {
                        var published = baseline
                        for (group, records) in merged {
                            for (id, field) in records where field.device == device {
                                published[group, default: [:]][id] = field
                            }
                        }
                        if published != baseline {
                            defaults.set(try JSONEncoder().encode(published), forKey: key)
                        }
                        if Task.isCancelled { return }
                        continue
                    }
                    switch domain {
                    case .glossaries:
                        for (language, records) in merged {
                            let entries = Self.entries(records)
                            if Set(try CommonGlossaryStore.terms(for: language, defaults: defaults)) != Set(entries) {
                                defaults.set(try JSONEncoder().encode(entries), forKey: CommonGlossaryStore.prefix + language)
                                revision += 1
                            }
                        }
                    case .proofreading(let theme):
                        let fields = merged["style", default: [:]].compactMapValues(\.target)
                        if theme.proofreadingStyle != fields { try theme.applyProofreadingStyle(fields) }
                    }
                    defaults.set(try JSONEncoder().encode(merged), forKey: key)
                    errorMessage = nil
                } catch {
                    if !Task.isCancelled { errorMessage = error.localizedDescription }
                }
            }
        }
    }

    nonisolated private static func entries(_ records: [String: Field]) -> [TranslationGlossaryEntry] {
        records.values.compactMap { field in
            field.target.map { TranslationGlossaryEntry(source: field.source, target: $0) }
        }.sorted { $0.source < $1.source }
    }

    @concurrent private static func exchange(_ local: Records, in folder: URL, directoryName: String,
                                             adoptingStyle: Bool, device: UUID) async throws -> Records {
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        let directory = folder.appendingPathComponent(directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let own = directory.appendingPathComponent(device.uuidString + ".json")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var merged: Records = adoptingStyle ? [:] : local
        var published: Records = [:]
        for file in files.map(UbiquitousPath.logicalURL(for:)) where file.pathExtension == "json" {
            try Task.checkCancellation()
            if case .placeholder = UbiquitousPath.presence(of: file) {
                try SharedTaskDocuments.requestDownload(file)
                throw SharedDocumentError.downloadRequired
            }
            let records = try NSFileCoordinator().read(at: file) { try JSONDecoder().decode(Records.self, from: Data(contentsOf: $0)) }
            if file.standardizedFileURL == own.standardizedFileURL { published = records }
            for (language, entries) in records {
                for (id, entry) in entries {
                    guard id == entry.source.lowercased(), !id.isEmpty, entry.counter > 0, entry.counter < Int.max else {
                        throw DomainValidationError.invalidTranslationBrief
                    }
                    if let old = merged[language]?[id], (old.counter, old.device.uuidString) >= (entry.counter, entry.device.uuidString) { continue }
                    merged[language, default: [:]][id] = entry
                }
            }
        }
        if adoptingStyle && merged.isEmpty { merged = local }
        if directoryName == "Glossaries" {
            for records in merged.values { try TranslationBrief(glossary: entries(records)).validate() }
        }
        try Task.checkCancellation()
        let updates = merged.mapValues { $0.filter { $0.value.device == device } }.filter { !$0.value.isEmpty }
        if published != updates {
            try NSFileCoordinator().write(at: own) { try JSONEncoder().encode(updates).write(to: $0, options: .atomic) }
        }
        return merged
    }

    func waitUntilIdle() async { await work?.value }
}
