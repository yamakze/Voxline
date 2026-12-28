import Foundation
import Observation
import CryptoKit
import VoxlineCore

public enum SharedDocumentError: Error, LocalizedError, Equatable {
    case changed, conflict, downloadRequired, missingFolder, busy, invalidRepository
    public var errorDescription: String? {
        switch self {
        case .invalidRepository: String(localized: "所选文件夹不是可用的 Voxline 同步库，请检查目录和版本。", bundle: voxlineLocalizationBundle)
        case .changed: String(localized: "任务已在另一设备修改，请保留当前草稿并重新读取或另存副本。", bundle: voxlineLocalizationBundle)
        case .conflict: String(localized: "任务存在冲突版本，请先选择保留版本。", bundle: voxlineLocalizationBundle)
        case .downloadRequired: String(localized: "文件尚未下载，请先下载后重试。", bundle: voxlineLocalizationBundle)
        case .missingFolder: String(localized: "同步文件夹不可用，请重新选择。", bundle: voxlineLocalizationBundle)
        case .busy: String(localized: "任务正在处理，请停止后调整同步设置。", bundle: voxlineLocalizationBundle)
        }
    }
}

private final class WeakFilePresenterBox: @unchecked Sendable {
    weak var value: (any NSFilePresenter)?
}

/// Coordinates complete Task documents; device order and worker ownership never enter this directory.
@Observable @MainActor
public final class SharedTaskDocuments {
    public let directory: URL
    public var discoveredURLs: [URL] = []
    private var snapshotDigests: [URL: String] = [:]
    private struct LocalCheckpoint: Sendable {
        let url: URL
        let expectedCloudDigest: String?
        let baseDigest: String
        let task: ProcessingTask
        let encodedData: Data?
        let revision: UUID
        let lastSeq: UInt64
    }
    private struct RecoveryMetadata: Codable, Sendable { let baselineDigest: String? }
    private let recoveryDirectory: URL?
    private var pending: [URL: LocalCheckpoint] = [:]
    @ObservationIgnored private let presenterBox = WeakFilePresenterBox()
    @ObservationIgnored private var inFlightPublishes: [URL: Task<Void, any Error>] = [:]
    @ObservationIgnored public var onPublicationStateChanged: (@MainActor () -> Void)?

    public var filePresenter: (any NSFilePresenter)? {
        get { presenterBox.value }
        set { presenterBox.value = newValue }
    }

    public enum PublicationFailure: Equatable, Sendable {
        case conflict, failed(String)
        public var message: String {
            switch self {
            case .conflict: SharedDocumentError.conflict.localizedDescription
            case .failed(let message): message
            }
        }
    }
    public private(set) var publicationErrors: [URL: PublicationFailure] = [:]
    public var pendingURLs: [URL] { Array(pending.keys) }
    var repositoryIdentity: UUID? { recoveryDirectory.flatMap { UUID(uuidString: $0.lastPathComponent) } }
    public var savesCheckpointsLocally: Bool { recoveryDirectory != nil }

    /// Off-main-actor factory used during startup and folder activation to avoid blocking the UI thread.
    public static func open(directory: URL, recoveryDirectory: URL? = nil, expectedRepository: UUID? = nil) async throws -> SharedTaskDocuments {
        guard directory.isFileURL else { throw SharedDocumentError.missingFolder }
        let loaded = try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            var local: URL?
            if let recoveryDirectory {
                let previous = scopedRecoveryDirectory(for: directory, base: recoveryDirectory)
                if directory.lastPathComponent == "Tasks" {
                    let root = directory.deletingLastPathComponent()
                    if expectedRepository == nil { try fm.createDirectory(at: root, withIntermediateDirectories: true) }
                    let id = try repositoryID(in: root, expected: expectedRepository)
                    let target = recoveryDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
                    if fm.fileExists(atPath: previous.path), !fm.fileExists(atPath: target.path) {
                        try fm.moveItem(at: previous, to: target)
                    }
                    local = target
                } else {
                    local = previous
                }
            }
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            return try loadRecoveryRecords(directory: directory, recoveryDirectory: local)
        }.value
        return SharedTaskDocuments(directory: directory, recovery: loaded)
    }

    private struct Manifest: Codable {
        let application: String
        let schemaVersion: Int
        let repositoryID: UUID
    }

    nonisolated private static func repositoryID(in folder: URL, expected: UUID?) throws -> UUID {
        let file = folder.appendingPathComponent("repository.json")
        if case .placeholder = UbiquitousPath.presence(of: file) {
            try requestDownload(file)
            throw SharedDocumentError.downloadRequired
        }
        var id = UUID()
        try NSFileCoordinator().write(at: file) { url in
            if FileManager.default.fileExists(atPath: url.path) {
                let manifest: Manifest
                do { manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url)) }
                catch is DecodingError { throw SharedDocumentError.invalidRepository }
                guard manifest.application == "Voxline", manifest.schemaVersion == 1 else {
                    throw SharedDocumentError.invalidRepository
                }
                guard expected == nil || manifest.repositoryID == expected else { throw SharedDocumentError.invalidRepository }
                id = manifest.repositoryID
            } else {
                guard expected == nil else { throw SharedDocumentError.missingFolder }
                let manifest = Manifest(application: "Voxline", schemaVersion: 1, repositoryID: id)
                try JSONEncoder().encode(manifest).write(to: url, options: .withoutOverwriting)
            }
        }
        return id
    }

    private struct Recovery: Sendable {
        let directory: URL?
        var records: [URL: LocalCheckpoint] = [:]
        var failures: [URL: String] = [:]
    }

    public let recoveryFailures: [URL: String]

    private init(directory: URL, recovery: Recovery) {
        self.directory = directory
        recoveryDirectory = recovery.directory
        recoveryFailures = recovery.failures
        pending = recovery.records
        snapshotDigests = pending.compactMapValues(\.expectedCloudDigest)
    }

    nonisolated static func digest(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func scopedRecoveryDirectory(for directory: URL, base: URL) -> URL {
        base.appendingPathComponent(SHA256.hash(data: Data(directory.standardizedFileURL.path.utf8))
            .map { String(format: "%02x", $0) }.joined(), isDirectory: true)
    }

    nonisolated private static func containsURL(_ url: URL, in directory: URL) -> Bool {
        let logical = UbiquitousPath.logicalURL(for: url)
        return logical.deletingLastPathComponent() == directory.standardizedFileURL
            && logical.pathExtension == "voxline"
    }

    nonisolated private static func loadRecoveryRecords(directory: URL, recoveryDirectory local: URL?) throws -> Recovery {
        var recovery = Recovery(directory: local)
        guard let local else { return recovery }
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let files = try FileManager.default.contentsOfDirectory(at: local, includingPropertiesForKeys: nil)
        for folder in files where folder.pathExtension == "checkpoint" {
            let url = directory.appendingPathComponent(folder.deletingPathExtension().lastPathComponent).standardizedFileURL
            do {
                guard containsURL(url, in: directory) else { throw SharedDocumentError.changed }
                let metadata = try JSONDecoder().decode(RecoveryMetadata.self,
                    from: Data(contentsOf: folder.appendingPathComponent("metadata.json")))
                let latestURL = folder.appendingPathComponent("latest.voxline")
                let journalURL = folder.appendingPathComponent("delta.journal")
                let recovered = try TaskJournal.recover(snapshotURL: latestURL, journalURL: journalURL)
                guard !recovered.isConflict else { throw SharedDocumentError.changed }
                let rawData = recovered.hasPendingEntries ? nil : try Data(contentsOf: latestURL)
                recovery.records[url] = LocalCheckpoint(url: url, expectedCloudDigest: metadata.baselineDigest,
                    baseDigest: recovered.snapshotDigest, task: recovered.task, encodedData: rawData,
                    revision: UUID(), lastSeq: recovered.lastSequence)
            } catch {
                // Never replace or delete unreadable local work. Other documents can still publish.
                recovery.failures[url] = folder.path + " — " + error.localizedDescription
            }
        }
        return recovery
    }

    public func contains(_ url: URL) -> Bool {
        Self.containsURL(url, in: directory)
    }

    /// Bounded concurrent loading for multi-document refreshes and directory scans.
    func loadTasks(_ urls: [URL], maxConcurrency: Int = 6, recordSnapshot: Bool = true) async -> [(url: URL, result: Result<ProcessingTask, any Error>)] {
        guard !urls.isEmpty else { return [] }
        let limit = max(1, maxConcurrency)
        struct LoadJob: Sendable {
            let index: Int
            let url: URL
            let key: URL
            let localTask: ProcessingTask?
            let baselineDigest: String?
        }
        let jobs = urls.enumerated().map { index, url in
            let key = url.standardizedFileURL
            return LoadJob(index: index, url: url, key: key, localTask: pending[key]?.task, baselineDigest: snapshotDigests[key])
        }
        let presenter = presenterBox
        typealias Loaded = (digest: String?, task: ProcessingTask)
        var ordered = Array<Result<ProcessingTask, Error>?>(repeating: nil, count: jobs.count)
        await withTaskGroup(of: (LoadJob, Result<Loaded, Error>).self) { group in
            var iterator = jobs.makeIterator()
            func enqueueNext() {
                guard let job = iterator.next() else { return }
                group.addTask(priority: .utility) {
                    let result = Result<Loaded, Error> {
                        try Task.checkCancellation()
                        if var localTask = job.localTask {
                            localTask.interruptRunningItems()
                            return (nil, localTask)
                        }
                        let access = job.url.startAccessingSecurityScopedResource()
                        defer { if access { job.url.stopAccessingSecurityScopedResource() } }
                        let data = try Self.coordinatedRead(job.url, presenter: presenter.value)
                        var task = try TaskDocumentCodec.decode(data)
                        task.interruptRunningItems()
                        return (Self.digest(of: data), task)
                    }
                    return (job, result)
                }
            }
            for _ in 0..<min(limit, jobs.count) { enqueueNext() }
            for await (job, result) in group {
                enqueueNext()
                ordered[job.index] = result.map { loaded in
                    if recordSnapshot, job.localTask == nil, pending[job.key] == nil,
                       let digest = loaded.digest, snapshotDigests[job.key] == job.baselineDigest {
                        snapshotDigests[job.key] = digest
                    }
                    return loaded.task
                }
            }
        }
        return zip(urls, ordered).compactMap { url, result in result.map { (url, $0) } }
    }

    func writeValidated(_ data: Data, to url: URL) throws {
        let key = url.standardizedFileURL
        let dataDigest = Self.digest(of: data)
        try Self.write(data, dataDigest: dataDigest, to: url, expectedDigest: snapshotDigests[key], presenter: presenterBox.value)
        snapshotDigests[key] = dataDigest
    }

    func writeValidatedAsync(_ data: Data, to url: URL) async throws {
        let key = url.standardizedFileURL
        let expected = snapshotDigests[key]
        let dataDigest = try await Task.detached(priority: .utility) { [presenterBox] in
            let digest = Self.digest(of: data)
            try Self.write(data, dataDigest: digest, to: url, expectedDigest: expected, presenter: presenterBox.value)
            return digest
        }.value
        snapshotDigests[key] = dataDigest
    }

    func readTaskAsync(_ url: URL, recordSnapshot: Bool = true) async throws -> ProcessingTask {
        let loaded = await loadTasks([url], recordSnapshot: recordSnapshot)
        guard let entry = loaded.first else { throw CocoaError(.fileReadUnknown) }
        return try entry.result.get()
    }

    /// Record both sides of a migration collision without accepting the remote bytes as an editable baseline.
    func stageConflict(_ data: Data, at url: URL) throws {
        try saveCheckpoint(data, to: url)
        recordPublicationError(SharedDocumentError.changed, for: url.standardizedFileURL)
    }

    func discardCheckpoint(at url: URL) throws {
        let key = url.standardizedFileURL
        guard pending[key] != nil, let recoveryDirectory else { return }
        let folder = recoveryDirectory.appendingPathComponent(key.lastPathComponent).appendingPathExtension("checkpoint")
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
        pending[key] = nil
        publicationErrors[key] = nil
        onPublicationStateChanged?()
    }

    /// Durable local recovery precedes cloud publication. The first cloud version digest remains the baseline.
    func saveCheckpoint(_ data: Data, task: ProcessingTask? = nil, to url: URL) throws {
        let key = url.standardizedFileURL
        if recoveryFailures[key] != nil { throw SharedDocumentError.changed }
        let expected = pending[key]?.expectedCloudDigest ?? snapshotDigests[key]
        let decoded = try task ?? TaskDocumentCodec.decode(data)
        let dataDigest = Self.digest(of: data)
        let checkpoint = LocalCheckpoint(url: key, expectedCloudDigest: expected, baseDigest: dataDigest,
                                         task: decoded, encodedData: data, revision: UUID(), lastSeq: 0)
        guard let recoveryDirectory else { throw SharedDocumentError.missingFolder }
        try Self.storeCheckpointFile(data: data, expectedCloudDigest: expected, for: key,
                                     in: recoveryDirectory, creating: pending[key] == nil)
        pending[key] = checkpoint
        onPublicationStateChanged?()
    }

    /// Append a delta to local sync recovery without rewriting the full snapshot on every edit or worker batch.
    func saveDeltaCheckpoint(from previous: ProcessingTask, to current: ProcessingTask, delta: TaskDocumentDelta, at url: URL) throws {
        let key = url.standardizedFileURL
        if recoveryFailures[key] != nil { throw SharedDocumentError.changed }
        guard let recoveryDirectory else { throw SharedDocumentError.missingFolder }
        let folder = recoveryDirectory.appendingPathComponent(key.lastPathComponent).appendingPathExtension("checkpoint")
        let journalURL = folder.appendingPathComponent("delta.journal")
        if let existing = pending[key] {
            let nextSeq = existing.lastSeq + 1
            let line = try TaskJournal.encodeDeltaLine(delta, seq: nextSeq)
            try TaskJournal.appendEncodedDelta(line, baseDigest: existing.baseDigest, to: journalURL)
            pending[key] = LocalCheckpoint(url: key, expectedCloudDigest: existing.expectedCloudDigest,
                baseDigest: existing.baseDigest, task: current, encodedData: nil, revision: UUID(), lastSeq: nextSeq)
            onPublicationStateChanged?()
            return
        }
        let expected = snapshotDigests[key]
        let staging = recoveryDirectory.appendingPathComponent(".\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        let stagedLatest = staging.appendingPathComponent("latest.voxline")
        let baseDigest: String
        if let expected, FileManager.default.fileExists(atPath: url.path) {
            // APFS clonefile copies the clean baseline without duplicating data blocks on disk.
            try FileManager.default.copyItem(at: url, to: stagedLatest)
            let clonedDigest = Self.digest(of: try Data(contentsOf: stagedLatest))
            if clonedDigest == expected {
                baseDigest = expected
            } else {
                try FileManager.default.removeItem(at: stagedLatest)
                let fallback = try TaskDocumentCodec.encode(previous)
                try fallback.write(to: stagedLatest)
                baseDigest = Self.digest(of: fallback)
            }
        } else {
            let fallback = try TaskDocumentCodec.encode(previous)
            try fallback.write(to: stagedLatest)
            baseDigest = Self.digest(of: fallback)
        }
        try JSONEncoder().encode(RecoveryMetadata(baselineDigest: expected))
            .write(to: staging.appendingPathComponent("metadata.json"))
        let firstLine = try TaskJournal.encodeDeltaLine(delta, seq: 1)
        try TaskJournal.appendEncodedDelta(firstLine, baseDigest: baseDigest,
                                           to: staging.appendingPathComponent("delta.journal"))
        try FileManager.default.moveItem(at: staging, to: folder)
        pending[key] = LocalCheckpoint(url: key, expectedCloudDigest: expected, baseDigest: baseDigest,
                                       task: current, encodedData: nil, revision: UUID(), lastSeq: 1)
        onPublicationStateChanged?()
    }

    /// Initial publication stores the baseline digest metadata and latest bytes together; later full saves replace latest and retire delta logs.
    nonisolated private static func storeCheckpointFile(data: Data, expectedCloudDigest: String?, for url: URL,
                                                        in recoveryDirectory: URL, creating: Bool) throws {
        let folder = recoveryDirectory.appendingPathComponent(url.lastPathComponent).appendingPathExtension("checkpoint")
        if !creating {
            try data.write(to: folder.appendingPathComponent("latest.voxline"), options: .atomic)
            let journal = folder.appendingPathComponent("delta.journal")
            if FileManager.default.fileExists(atPath: journal.path) {
                try FileManager.default.removeItem(at: journal)
            }
            return
        }
        let staging = recoveryDirectory.appendingPathComponent(".\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        try JSONEncoder().encode(RecoveryMetadata(baselineDigest: expectedCloudDigest))
            .write(to: staging.appendingPathComponent("metadata.json"))
        try data.write(to: staging.appendingPathComponent("latest.voxline"))
        try FileManager.default.moveItem(at: staging, to: folder)
    }

    nonisolated private static func updateBaselineDigest(_ digest: String, for url: URL, in recoveryDirectory: URL) throws {
        let folder = recoveryDirectory.appendingPathComponent(url.lastPathComponent).appendingPathExtension("checkpoint")
        try JSONEncoder().encode(RecoveryMetadata(baselineDigest: digest))
            .write(to: folder.appendingPathComponent("metadata.json"), options: .atomic)
    }

    /// Publishes a pending checkpoint off the main actor; coalesces concurrent publishes per URL.
    public func publishCheckpointAsync(at url: URL) async throws {
        let key = url.standardizedFileURL
        if let existing = inFlightPublishes[key] { return try await existing.value }
        guard pending[key] != nil, let recoveryDirectory else { return }
        let work = Task { @MainActor in
            defer { inFlightPublishes[key] = nil }
            do {
                while let checkpoint = pending[key] {
                    let presenter = presenterBox
                    let publishedDigest = try await Task.detached(priority: .utility) {
                        let data = try checkpoint.encodedData ?? TaskDocumentCodec.encode(checkpoint.task)
                        let digest = Self.digest(of: data)
                        try Self.write(data, dataDigest: digest, to: key, expectedDigest: checkpoint.expectedCloudDigest,
                                       presenter: presenter.value, replayingCheckpoint: true)
                        return digest
                    }.value
                    snapshotDigests[key] = publishedDigest
                    // No suspension between comparing the saved revision and retiring its local checkpoint.
                    if pending[key]?.revision == checkpoint.revision {
                        try FileManager.default.removeItem(at: recoveryDirectory.appendingPathComponent(key.lastPathComponent)
                            .appendingPathExtension("checkpoint"))
                        pending[key] = nil
                    } else if let newer = pending[key] {
                        try Self.updateBaselineDigest(publishedDigest, for: key, in: recoveryDirectory)
                        pending[key] = LocalCheckpoint(url: key, expectedCloudDigest: publishedDigest,
                            baseDigest: newer.baseDigest, task: newer.task, encodedData: newer.encodedData,
                            revision: newer.revision, lastSeq: newer.lastSeq)
                    }
                    publicationErrors[key] = nil
                    onPublicationStateChanged?()
                }
            } catch {
                recordPublicationError(error, for: key)
                throw error
            }
        }
        inFlightPublishes[key] = work
        try await work.value
    }

    private func recordPublicationError(_ error: any Error, for key: URL) {
        if let error = error as? SharedDocumentError, error == .changed || error == .conflict {
            publicationErrors[key] = .conflict
        } else {
            publicationErrors[key] = .failed(error.localizedDescription)
        }
        onPublicationStateChanged?()
    }

    nonisolated private static func write(_ data: Data, dataDigest: String, to url: URL, expectedDigest: String?,
                                          presenter: (any NSFilePresenter)?, replayingCheckpoint: Bool = false) throws {
        try NSFileCoordinator(filePresenter: presenter).write(at: url) { destination in
            let currentDigest = try currentVersion(at: destination).map(Self.digest(of:))
            // A crash can leave a successfully published checkpoint in local recovery.
            if replayingCheckpoint && currentDigest == dataDigest { return }
            guard currentDigest == expectedDigest else { throw SharedDocumentError.changed }
            try data.write(to: destination, options: .atomic)
        }
    }

    public func removeAsync(_ url: URL) async throws {
        try await publishCheckpointAsync(at: url)
        let key = url.standardizedFileURL
        let expected = snapshotDigests[key]
        let presenter = presenterBox
        try await Task.detached(priority: .utility) {
            try NSFileCoordinator(filePresenter: presenter.value).write(at: url, options: .forDeleting) { coordinatedURL in
                guard try Self.currentVersion(at: coordinatedURL).map(Self.digest(of:)) == expected else { throw SharedDocumentError.changed }
                try FileManager.default.removeItem(at: coordinatedURL)
            }
        }.value
        snapshotDigests[key] = nil
        publicationErrors[key] = nil
        onPublicationStateChanged?()
    }

    nonisolated private static func currentVersion(at url: URL) throws -> Data? {
        try Self.requireDownloaded(url, allowingMissing: true)
        guard NSFileVersion.unresolvedConflictVersionsOfItem(at: url)?.isEmpty != false else { throw SharedDocumentError.conflict }
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    public struct Version: Identifiable, Sendable {
        public let id: UUID
        public let task: ProcessingTask
        public let modifiedAt: Date?
        public let deviceName: String?
        public enum Origin: Sendable { case shared, localRecovery, conflict }
        public let origin: Origin
    }
    private var presentedLocalRevision: UUID?
    private var presentedCloudData: Data?
    public private(set) var versionReadErrors: [String] = []
    private struct PresentedEntry {
        let url: URL
        let data: Data
        let task: ProcessingTask?
        let version: NSFileVersion?
    }
    private var presentedVersions: [UUID: PresentedEntry] = [:]

    private struct LoadedVersions: @unchecked Sendable {
        let cloudData: Data?
        let localRevision: UUID?
        let versions: [Version]
        let presented: [UUID: PresentedEntry]
        let readErrors: [String]
    }

    public func versionsAsync(at url: URL) async throws -> [Version] {
        let entry = pending[url.standardizedFileURL]
        let presenter = presenterBox
        let loaded = try await Task.detached(priority: .utility) {
            let localData = try entry.map { try $0.encodedData ?? TaskDocumentCodec.encode($0.task) }
            return try Self.loadVersions(at: url, localData: localData, localRevision: entry?.revision, presenter: presenter.value)
        }.value
        applyLoadedVersions(loaded)
        return loaded.versions
    }

    private func applyLoadedVersions(_ loaded: LoadedVersions) {
        presentedCloudData = loaded.cloudData
        presentedLocalRevision = loaded.localRevision
        presentedVersions = loaded.presented
        versionReadErrors = loaded.readErrors
    }

    nonisolated private static func loadVersions(at url: URL, localData: Data?, localRevision: UUID?,
                                                 presenter: (any NSFilePresenter)?) throws -> LoadedVersions {
        var versions: [Version] = []
        var presented: [UUID: PresentedEntry] = [:]
        var readErrors: [String] = []
        let current: Data?
        do { current = try Self.coordinatedRead(url, allowingConflict: true, presenter: presenter) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { current = nil }
        var candidates: [(data: Data, origin: Version.Origin, version: NSFileVersion?)] = []
        if let current { candidates.append((current, .shared, NSFileVersion.currentVersionOfItem(at: url))) }
        if let localData, localData != current {
            candidates.append((localData, .localRecovery, nil))
        }
        for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [] {
            candidates.append((try Data(contentsOf: version.url), .conflict, version))
        }
        for candidate in candidates {
            let id = UUID()
            let task: ProcessingTask?
            do { task = try TaskDocumentCodec.decode(candidate.data) }
            catch {
                task = nil
                readErrors.append(String(localized: "版本无法读取：\(error.localizedDescription)", bundle: voxlineLocalizationBundle))
            }
            presented[id] = PresentedEntry(url: url, data: candidate.data, task: task, version: candidate.origin == .conflict ? candidate.version : nil)
            if let task {
                versions.append(.init(id: id, task: task, modifiedAt: candidate.version?.modificationDate,
                    deviceName: candidate.version?.localizedNameOfSavingComputer, origin: candidate.origin))
            }
        }
        return LoadedVersions(cloudData: current, localRevision: localRevision, versions: versions, presented: presented, readErrors: readErrors)
    }

    private struct ResolutionSnapshot: @unchecked Sendable {
        let selectedData: Data
        let chosen: ProcessingTask
        let encodedChosen: Data
        let expectedCloudData: Data?
        let presented: [PresentedEntry]
        let directory: URL
        let recoveryDirectory: URL?
    }

    private func prepareResolution(_ id: UUID, at url: URL) throws -> ResolutionSnapshot {
        guard let selected = presentedVersions[id], selected.url == url,
              var chosen = selected.task, pending[url.standardizedFileURL]?.revision == presentedLocalRevision else {
            throw SharedDocumentError.changed
        }
        chosen.interruptRunningItems()
        let data = try TaskDocumentCodec.encode(chosen)
        let presented = presentedVersions.values.filter { $0.url == url }
        return ResolutionSnapshot(selectedData: selected.data, chosen: chosen, encodedChosen: data,
            expectedCloudData: presentedCloudData, presented: presented,
            directory: directory, recoveryDirectory: recoveryDirectory)
    }

    nonisolated private static func applyResolution(_ snapshot: ResolutionSnapshot, at url: URL, presenter: (any NSFilePresenter)?) throws -> [(URL, Data)] {
        var extraSnapshots: [(URL, Data)] = []
        try NSFileCoordinator(filePresenter: presenter).write(at: url) { coordinatedURL in
            let current: Data?
            do { current = try Data(contentsOf: coordinatedURL) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { current = nil }
            guard current == snapshot.expectedCloudData else { throw SharedDocumentError.changed }
            let conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: coordinatedURL) ?? []
            guard conflicts.count == snapshot.presented.filter({ $0.version != nil }).count,
                  conflicts.allSatisfy({ actual in snapshot.presented.contains { ($0.version?.persistentIdentifier as? NSObject)?.isEqual(actual.persistentIdentifier) == true } }) else {
                throw SharedDocumentError.changed
            }
            for version in snapshot.presented where version.data != snapshot.selectedData {
                if let task = version.task {
                    let copy = try task.duplicated()
                    let target = snapshot.directory.appendingPathComponent(copy.id.uuidString).appendingPathExtension("voxline")
                    let encoded = try TaskDocumentCodec.encode(copy)
                    guard !FileManager.default.fileExists(atPath: target.path) else { throw SharedDocumentError.changed }
                    try encoded.write(to: target, options: .atomic)
                    extraSnapshots.append((target.standardizedFileURL, encoded))
                } else {
                    // Keep undecodable bytes outside the active task list before explicit replacement.
                    let archive = (snapshot.recoveryDirectory ?? snapshot.directory)
                        .appendingPathComponent("UnreadableVersions", isDirectory: true)
                    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
                    try version.data.write(to: archive.appendingPathComponent(UUID().uuidString).appendingPathExtension("voxline"), options: .atomic)
                }
            }
            try snapshot.encodedChosen.write(to: coordinatedURL, options: .atomic)
            for conflict in conflicts { conflict.isResolved = true }
            try NSFileVersion.removeOtherVersionsOfItem(at: coordinatedURL)
        }
        return extraSnapshots
    }

    private func finishResolution(url: URL, chosenData: Data, extraSnapshots: [(URL, Data)]) throws {
        let key = url.standardizedFileURL
        snapshotDigests[key] = Self.digest(of: chosenData)
        for (extraURL, extraData) in extraSnapshots { snapshotDigests[extraURL] = Self.digest(of: extraData) }
        if pending[key] != nil, let recoveryDirectory {
            try FileManager.default.removeItem(at: recoveryDirectory.appendingPathComponent(url.lastPathComponent).appendingPathExtension("checkpoint"))
            pending[key] = nil
            publicationErrors[key] = nil
        }
        presentedVersions = [:]
        versionReadErrors = []
        onPublicationStateChanged?()
    }

    public func keepVersionAsync(_ id: UUID, at url: URL) async throws -> ProcessingTask {
        let snapshot = try prepareResolution(id, at: url)
        let presenter = presenterBox
        let extras = try await Task.detached(priority: .utility) {
            try Self.applyResolution(snapshot, at: url, presenter: presenter.value)
        }.value
        try finishResolution(url: url, chosenData: snapshot.encodedChosen, extraSnapshots: extras)
        return snapshot.chosen
    }

    nonisolated public static func requestDownload(_ url: URL) throws {
        let logical = UbiquitousPath.logicalURL(for: url)
        let target: URL
        switch UbiquitousPath.presence(of: logical) {
        case .downloaded: return
        case .placeholder(let existing): target = existing
        case .missing: target = logical
        }
        let values = try target.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus != .current {
            try FileManager.default.startDownloadingUbiquitousItem(at: target)
        }
    }

    nonisolated private static func coordinatedRead(_ url: URL, allowingConflict: Bool = false, presenter: (any NSFilePresenter)? = nil) throws -> Data {
        try Self.requireDownloaded(url, allowingMissing: false)
        if !allowingConflict, NSFileVersion.unresolvedConflictVersionsOfItem(at: url)?.isEmpty == false { throw SharedDocumentError.conflict }
        return try NSFileCoordinator(filePresenter: presenter).read(at: url) { try Data(contentsOf: $0) }
    }

    nonisolated private static func requireDownloaded(_ url: URL, allowingMissing: Bool) throws {
        let logical = UbiquitousPath.logicalURL(for: url)
        switch UbiquitousPath.presence(of: logical) {
        case .downloaded: return
        case .placeholder: throw SharedDocumentError.downloadRequired
        case .missing:
            if allowingMissing { return }
            throw CocoaError(.fileReadNoSuchFile)
        }
    }
}

extension NSFileCoordinator {
    public func read<T>(at url: URL, _ operation: (URL) throws -> T) throws -> T {
        var result: Result<T, Error>?
        var error: NSError?
        coordinate(readingItemAt: url, options: [], error: &error) { source in result = Result { try operation(source) } }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    public func write(at url: URL, options: WritingOptions = [], _ operation: (URL) throws -> Void) throws {
        var result: Result<Void, Error>?
        var error: NSError?
        coordinate(writingItemAt: url, options: options, error: &error) { target in result = Result { try operation(target) } }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        try result.get()
    }
}
