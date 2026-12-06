import Foundation
import Observation
import CryptoKit
import VoxlineCore

public enum SharedDocumentError: Error, LocalizedError, Equatable {
    case changed, conflict, downloadRequired, missingFolder, busy
    public var errorDescription: String? {
        switch self {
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
    private var snapshots: [URL: Data] = [:]
    private struct LocalCheckpoint: Decodable, Sendable {
        let url: URL
        let expectedCloudData: Data?
        let data: Data
    }
    private struct RecoveryMetadata: Codable, Sendable { let hasBaseline: Bool }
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
    public var savesCheckpointsLocally: Bool { recoveryDirectory != nil }

    public init(directory: URL, recoveryDirectory: URL? = nil) throws {
        guard directory.isFileURL else { throw SharedDocumentError.missingFolder }
        self.directory = directory
        // A separate local directory per selected shared folder keeps pending work across restart.
        self.recoveryDirectory = recoveryDirectory.map {
            Self.scopedRecoveryDirectory(for: directory, base: $0)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let local = self.recoveryDirectory {
            let loaded = try Self.loadRecoveryRecords(directory: directory, recoveryDirectory: local)
            for (key, checkpoint) in loaded {
                pending[key] = checkpoint
                snapshots[key] = checkpoint.expectedCloudData
            }
        }
    }

    /// Off-main-actor factory used during startup and folder activation to avoid blocking the UI thread.
    public static func open(directory: URL, recoveryDirectory: URL? = nil) async throws -> SharedTaskDocuments {
        guard directory.isFileURL else { throw SharedDocumentError.missingFolder }
        let scopedRecovery = recoveryDirectory.map { scopedRecoveryDirectory(for: directory, base: $0) }
        let loaded = try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard let scopedRecovery else { return [URL: LocalCheckpoint]() }
            return try Self.loadRecoveryRecords(directory: directory, recoveryDirectory: scopedRecovery)
        }.value
        return SharedTaskDocuments(directory: directory, scopedRecoveryDirectory: scopedRecovery, recovered: loaded)
    }

    private init(directory: URL, scopedRecoveryDirectory: URL?, recovered: [URL: LocalCheckpoint]) {
        self.directory = directory
        self.recoveryDirectory = scopedRecoveryDirectory
        for (key, checkpoint) in recovered {
            pending[key] = checkpoint
            snapshots[key] = checkpoint.expectedCloudData
        }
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

    nonisolated private static func loadRecoveryRecords(directory: URL, recoveryDirectory local: URL) throws -> [URL: LocalCheckpoint] {
        var loaded: [URL: LocalCheckpoint] = [:]
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let files = try FileManager.default.contentsOfDirectory(at: local, includingPropertiesForKeys: nil)
        for folder in files where folder.pathExtension == "checkpoint" {
            let url = directory.appendingPathComponent(folder.deletingPathExtension().lastPathComponent).standardizedFileURL
            guard containsURL(url, in: directory) else { throw SharedDocumentError.changed }
            let metadata = try JSONDecoder().decode(RecoveryMetadata.self,
                from: Data(contentsOf: folder.appendingPathComponent("metadata.json")))
            let data = try Data(contentsOf: folder.appendingPathComponent("latest.voxline"))
            let baseline = metadata.hasBaseline ? try Data(contentsOf: folder.appendingPathComponent("baseline.voxline")) : nil
            _ = try TaskDocumentCodec.decode(data)
            loaded[url] = LocalCheckpoint(url: url, expectedCloudData: baseline, data: data)
        }
        // Adopt any unpublished record left by the previous on-device format once.
        for file in files where file.pathExtension == "json" {
            let checkpoint = try JSONDecoder().decode(LocalCheckpoint.self, from: Data(contentsOf: file))
            guard containsURL(checkpoint.url, in: directory) else { throw SharedDocumentError.changed }
            let key = checkpoint.url.standardizedFileURL
            if loaded[key] == nil {
                _ = try TaskDocumentCodec.decode(checkpoint.data)
                try storeCheckpointFile(checkpoint, in: local, creating: true)
                loaded[key] = checkpoint
            }
            try FileManager.default.removeItem(at: file)
        }
        return loaded
    }

    public func contains(_ url: URL) -> Bool {
        Self.containsURL(url, in: directory)
    }

    public func read(_ url: URL, recordSnapshot: Bool = true) throws -> Data {
        if let checkpoint = pending[url.standardizedFileURL] { return checkpoint.data }
        let data = try Self.coordinatedRead(url, presenter: presenterBox.value)
        _ = try TaskDocumentCodec.decode(data)
        if recordSnapshot { snapshots[url.standardizedFileURL] = data }
        return data
    }

    /// Reads and decodes once, avoiding redundant JSON parsing across callers.
    func readTask(_ url: URL, recordSnapshot: Bool = true) throws -> ProcessingTask {
        let key = url.standardizedFileURL
        let data: Data
        if let checkpoint = pending[key] {
            data = checkpoint.data
        } else {
            data = try Self.coordinatedRead(url, presenter: presenterBox.value)
            if recordSnapshot { snapshots[key] = data }
        }
        return try TaskDocumentCodec.decode(data)
    }

    /// Native notifications read and decode off the main actor; an intervening local save wins.
    func loadTask(_ url: URL) async throws -> ProcessingTask {
        let key = url.standardizedFileURL
        let localData = pending[key]?.data
        let baseline = snapshots[key]
        let presenter = presenterBox
        let (data, task) = try await Task.detached(priority: .utility) {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let data = try localData ?? Self.coordinatedRead(url, presenter: presenter.value)
            var task = try TaskDocumentCodec.decode(data)
            task.interruptRunningItems()
            return (data, task)
        }.value
        if localData == nil, pending[key] == nil, snapshots[key] == baseline { snapshots[key] = data }
        return task
    }

    /// Bounded concurrent loading for multi-document refreshes and directory scans.
    func loadTasks(_ urls: [URL], maxConcurrency: Int = 6) async -> [(url: URL, result: Result<ProcessingTask, any Error>)] {
        guard !urls.isEmpty else { return [] }
        let limit = max(1, maxConcurrency)
        struct LoadJob: Sendable {
            let index: Int
            let url: URL
            let key: URL
            let localData: Data?
            let baseline: Data?
        }
        let jobs = urls.enumerated().map { index, url in
            let key = url.standardizedFileURL
            return LoadJob(index: index, url: url, key: key, localData: pending[key]?.data, baseline: snapshots[key])
        }
        let presenter = presenterBox
        let rawResults = await Task.detached(priority: .utility) {
            await withTaskGroup(of: (Int, URL, URL, Data?, Data?, Result<(Data, ProcessingTask), any Error>).self) { group in
                var output = [(Int, URL, URL, Data?, Data?, Result<(Data, ProcessingTask), any Error>)]()
                output.reserveCapacity(jobs.count)
                var nextIndex = 0
                func enqueue(_ job: LoadJob) {
                    group.addTask {
                        let result = Result<(Data, ProcessingTask), any Error> {
                            try Task.checkCancellation()
                            let access = job.url.startAccessingSecurityScopedResource()
                            defer { if access { job.url.stopAccessingSecurityScopedResource() } }
                            let data = try job.localData ?? Self.coordinatedRead(job.url, presenter: presenter.value)
                            var task = try TaskDocumentCodec.decode(data)
                            task.interruptRunningItems()
                            return (data, task)
                        }
                        return (job.index, job.url, job.key, job.localData, job.baseline, result)
                    }
                }
                while nextIndex < min(limit, jobs.count) {
                    enqueue(jobs[nextIndex]); nextIndex += 1
                }
                while let finished = await group.next() {
                    output.append(finished)
                    if nextIndex < jobs.count {
                        enqueue(jobs[nextIndex]); nextIndex += 1
                    }
                }
                return output
            }
        }.value
        var ordered = Array<(url: URL, result: Result<ProcessingTask, any Error>)?>(repeating: nil, count: urls.count)
        for (index, url, key, localData, baseline, outcome) in rawResults {
            switch outcome {
            case .success(let pair):
                if localData == nil, pending[key] == nil, snapshots[key] == baseline {
                    snapshots[key] = pair.0
                }
                ordered[index] = (url, .success(pair.1))
            case .failure(let error):
                ordered[index] = (url, .failure(error))
            }
        }
        return ordered.compactMap { $0 }
    }

    public func write(_ data: Data, to url: URL) throws {
        _ = try TaskDocumentCodec.decode(data)
        try writeValidated(data, to: url)
    }

    func writeValidated(_ data: Data, to url: URL) throws {
        let key = url.standardizedFileURL
        let expected = snapshots[key]
        try Self.coordinateWrite(url, options: [], presenter: presenterBox.value) { coordinatedURL in
            try Self.checkCurrentVersion(at: coordinatedURL, expected: expected)
            try data.write(to: coordinatedURL, options: .atomic)
        }
        snapshots[key] = data
    }

    func writeValidatedAsync(_ data: Data, to url: URL) async throws {
        let key = url.standardizedFileURL
        let expected = snapshots[key]
        let presenter = presenterBox
        try await Task.detached(priority: .utility) {
            try Self.coordinateWrite(url, options: [], presenter: presenter.value) { coordinatedURL in
                try Self.checkCurrentVersion(at: coordinatedURL, expected: expected)
                try data.write(to: coordinatedURL, options: .atomic)
            }
        }.value
        snapshots[key] = data
    }

    func readTaskAsync(_ url: URL, recordSnapshot: Bool = true) async throws -> ProcessingTask {
        let key = url.standardizedFileURL
        if let checkpoint = pending[key] {
            return try await Task.detached(priority: .utility) {
                try TaskDocumentCodec.decode(checkpoint.data)
            }.value
        }
        let presenter = presenterBox
        let (data, task) = try await Task.detached(priority: .utility) {
            let data = try Self.coordinatedRead(url, presenter: presenter.value)
            let task = try TaskDocumentCodec.decode(data)
            return (data, task)
        }.value
        if recordSnapshot, pending[key] == nil { snapshots[key] = data }
        return task
    }

    /// Durable local recovery precedes cloud publication. The first cloud version remains the baseline.
    func saveCheckpoint(_ data: Data, to url: URL) throws {
        let key = url.standardizedFileURL
        let expected: Data?
        if let previous = pending[key] { expected = previous.expectedCloudData }
        else { expected = snapshots[key] }
        let checkpoint = LocalCheckpoint(url: key, expectedCloudData: expected, data: data)
        guard let recoveryDirectory else { throw SharedDocumentError.missingFolder }
        try Self.storeCheckpointFile(checkpoint, in: recoveryDirectory, creating: pending[key] == nil)
        pending[key] = checkpoint
        onPublicationStateChanged?()
    }

    /// Initial publication creates the baseline and latest bytes together; later saves replace only latest.
    nonisolated private static func storeCheckpointFile(_ checkpoint: LocalCheckpoint, in recoveryDirectory: URL, creating: Bool) throws {
        let folder = recoveryDirectory.appendingPathComponent(checkpoint.url.lastPathComponent).appendingPathExtension("checkpoint")
        if !creating {
            try checkpoint.data.write(to: folder.appendingPathComponent("latest.voxline"), options: .atomic)
            return
        }
        let staging = recoveryDirectory.appendingPathComponent(".\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        if let baseline = checkpoint.expectedCloudData {
            try baseline.write(to: staging.appendingPathComponent("baseline.voxline"))
        }
        try JSONEncoder().encode(RecoveryMetadata(hasBaseline: checkpoint.expectedCloudData != nil))
            .write(to: staging.appendingPathComponent("metadata.json"))
        try checkpoint.data.write(to: staging.appendingPathComponent("latest.voxline"))
        try FileManager.default.moveItem(at: staging, to: folder)
    }

    nonisolated private static func updateBaselineFile(_ baseline: Data, for url: URL, in recoveryDirectory: URL) throws {
        let folder = recoveryDirectory.appendingPathComponent(url.lastPathComponent).appendingPathExtension("checkpoint")
        try baseline.write(to: folder.appendingPathComponent("baseline.voxline"), options: .atomic)
        try JSONEncoder().encode(RecoveryMetadata(hasBaseline: true))
            .write(to: folder.appendingPathComponent("metadata.json"), options: .atomic)
    }

    public func publishCheckpoint(at url: URL) throws {
        let key = url.standardizedFileURL
        guard let checkpoint = pending[key], let recoveryDirectory else { return }
        do {
            try Self.performPublish(checkpoint: checkpoint, url: url, presenter: presenterBox.value)
            snapshots[key] = checkpoint.data
            try FileManager.default.removeItem(at: recoveryDirectory.appendingPathComponent(url.lastPathComponent).appendingPathExtension("checkpoint"))
            pending[key] = nil
            publicationErrors[key] = nil
            onPublicationStateChanged?()
        } catch {
            recordPublicationError(error, for: key)
            throw error
        }
    }

    /// Publishes a pending checkpoint off the main actor; coalesces concurrent publishes per URL.
    public func publishCheckpointAsync(at url: URL) async throws {
        let key = url.standardizedFileURL
        while true {
            if let existing = inFlightPublishes[key] {
                _ = try? await existing.value
            }
            guard let checkpoint = pending[key], let recoveryDirectory else { return }
            let presenter = presenterBox
            let task = Task<Void, any Error> {
                try await Task.detached(priority: .utility) {
                    try Self.performPublish(checkpoint: checkpoint, url: url, presenter: presenter.value)
                }.value
            }
            inFlightPublishes[key] = task
            do {
                try await task.value
                inFlightPublishes[key] = nil
                snapshots[key] = checkpoint.data
                if pending[key]?.data == checkpoint.data {
                    try await Task.detached(priority: .utility) {
                        try FileManager.default.removeItem(at: recoveryDirectory.appendingPathComponent(url.lastPathComponent).appendingPathExtension("checkpoint"))
                    }.value
                    if pending[key]?.data == checkpoint.data {
                        pending[key] = nil
                        publicationErrors[key] = nil
                        onPublicationStateChanged?()
                        return
                    }
                }
                // A newer local edit arrived while publishing; advance baseline and loop to publish it.
                if let newer = pending[key] {
                    try await Task.detached(priority: .utility) {
                        try Self.updateBaselineFile(checkpoint.data, for: url, in: recoveryDirectory)
                    }.value
                    if let current = pending[key] {
                        pending[key] = LocalCheckpoint(url: key, expectedCloudData: checkpoint.data, data: current.data)
                    }
                    _ = newer
                }
                publicationErrors[key] = nil
                onPublicationStateChanged?()
            } catch {
                inFlightPublishes[key] = nil
                recordPublicationError(error, for: key)
                throw error
            }
        }
    }

    private func recordPublicationError(_ error: any Error, for key: URL) {
        if let error = error as? SharedDocumentError, error == .changed || error == .conflict {
            publicationErrors[key] = .conflict
        } else {
            publicationErrors[key] = .failed(error.localizedDescription)
        }
        onPublicationStateChanged?()
    }

    nonisolated private static func performPublish(checkpoint: LocalCheckpoint, url: URL, presenter: (any NSFilePresenter)?) throws {
        try coordinateWrite(url, options: [], presenter: presenter) { destination in
            try Self.requireDownloaded(destination, allowingMissing: true)
            guard NSFileVersion.unresolvedConflictVersionsOfItem(at: destination)?.isEmpty != false else {
                throw SharedDocumentError.conflict
            }
            // A crash after cloud write but before removing the recovery record is already published.
            let current: Data?
            do { current = try Data(contentsOf: destination) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { current = nil }
            if current != checkpoint.data {
                guard current == checkpoint.expectedCloudData else { throw SharedDocumentError.changed }
                try checkpoint.data.write(to: destination, options: .atomic)
            }
        }
    }

    public func remove(_ url: URL) throws {
        try publishCheckpoint(at: url)
        let key = url.standardizedFileURL
        let expected = snapshots[key]
        try Self.coordinateWrite(url, options: .forDeleting, presenter: presenterBox.value) { coordinatedURL in
            try Self.checkCurrentVersion(at: coordinatedURL, expected: expected)
            try FileManager.default.removeItem(at: coordinatedURL)
        }
        snapshots[key] = nil
        publicationErrors[key] = nil
        onPublicationStateChanged?()
    }

    public func removeAsync(_ url: URL) async throws {
        try await publishCheckpointAsync(at: url)
        let key = url.standardizedFileURL
        let expected = snapshots[key]
        let presenter = presenterBox
        try await Task.detached(priority: .utility) {
            try Self.coordinateWrite(url, options: .forDeleting, presenter: presenter.value) { coordinatedURL in
                try Self.checkCurrentVersion(at: coordinatedURL, expected: expected)
                try FileManager.default.removeItem(at: coordinatedURL)
            }
        }.value
        snapshots[key] = nil
        publicationErrors[key] = nil
        onPublicationStateChanged?()
    }

    public func checkCurrentVersion(at url: URL, expected: Data?) throws {
        try Self.checkCurrentVersion(at: url, expected: expected)
    }

    nonisolated public static func checkCurrentVersion(at url: URL, expected: Data?) throws {
        try Self.requireDownloaded(url, allowingMissing: true)
        guard NSFileVersion.unresolvedConflictVersionsOfItem(at: url)?.isEmpty != false else { throw SharedDocumentError.conflict }
        let current: Data?
        do { current = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { current = nil }
        guard current == expected else { throw SharedDocumentError.changed }
    }

    public struct Version: Identifiable, Sendable {
        public let id: UUID
        public let task: ProcessingTask
        public let modifiedAt: Date?
        public let deviceName: String?
        public enum Origin: Sendable { case shared, localRecovery, conflict }
        public let origin: Origin
    }
    private var presentedLocalData: Data?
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
        let localData: Data?
        let versions: [Version]
        let presented: [UUID: PresentedEntry]
        let readErrors: [String]
    }

    public func versions(at url: URL) throws -> [Version] {
        let loaded = try Self.loadVersions(at: url, localData: pending[url.standardizedFileURL]?.data, presenter: presenterBox.value)
        applyLoadedVersions(loaded)
        return loaded.versions
    }

    public func versionsAsync(at url: URL) async throws -> [Version] {
        let localData = pending[url.standardizedFileURL]?.data
        let presenter = presenterBox
        let loaded = try await Task.detached(priority: .utility) {
            try Self.loadVersions(at: url, localData: localData, presenter: presenter.value)
        }.value
        applyLoadedVersions(loaded)
        return loaded.versions
    }

    private func applyLoadedVersions(_ loaded: LoadedVersions) {
        presentedCloudData = loaded.cloudData
        presentedLocalData = loaded.localData
        presentedVersions = loaded.presented
        versionReadErrors = loaded.readErrors
    }

    nonisolated private static func loadVersions(at url: URL, localData: Data?, presenter: (any NSFilePresenter)?) throws -> LoadedVersions {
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
        return LoadedVersions(cloudData: current, localData: localData, versions: versions, presented: presented, readErrors: readErrors)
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
              selected.task != nil, pending[url.standardizedFileURL]?.data == presentedLocalData else {
            throw SharedDocumentError.changed
        }
        var chosen = try TaskDocumentCodec.decode(selected.data)
        chosen.interruptRunningItems()
        let data = try TaskDocumentCodec.encode(chosen)
        let presented = presentedVersions.values.filter { $0.url == url }
        return ResolutionSnapshot(selectedData: selected.data, chosen: chosen, encodedChosen: data,
            expectedCloudData: presentedCloudData, presented: presented,
            directory: directory, recoveryDirectory: recoveryDirectory)
    }

    nonisolated private static func applyResolution(_ snapshot: ResolutionSnapshot, at url: URL, presenter: (any NSFilePresenter)?) throws -> [(URL, Data)] {
        var extraSnapshots: [(URL, Data)] = []
        try coordinateWrite(url, options: [], presenter: presenter) { coordinatedURL in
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
        snapshots[key] = chosenData
        for (extraURL, extraData) in extraSnapshots { snapshots[extraURL] = extraData }
        if pending[key] != nil, let recoveryDirectory {
            try FileManager.default.removeItem(at: recoveryDirectory.appendingPathComponent(url.lastPathComponent).appendingPathExtension("checkpoint"))
            pending[key] = nil
            publicationErrors[key] = nil
        }
        presentedVersions = [:]
        versionReadErrors = []
        onPublicationStateChanged?()
    }

    /// Preserve every unselected complete version before resolving native conflict markers.
    public func keepVersion(_ id: UUID, at url: URL) throws -> ProcessingTask {
        let snapshot = try prepareResolution(id, at: url)
        let extras = try Self.applyResolution(snapshot, at: url, presenter: presenterBox.value)
        try finishResolution(url: url, chosenData: snapshot.encodedChosen, extraSnapshots: extras)
        return snapshot.chosen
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

    public static func requestDownload(_ url: URL) throws {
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
        var result: Result<Data, any Error>?
        var error: NSError?
        NSFileCoordinator(filePresenter: presenter).coordinate(readingItemAt: url, options: [], error: &error) { coordinatedURL in
            result = Result { try Data(contentsOf: coordinatedURL) }
        }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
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

    nonisolated private static func coordinateWrite(_ url: URL, options: NSFileCoordinator.WritingOptions,
                                                    presenter: (any NSFilePresenter)? = nil,
                                                    operation: (URL) throws -> Void) throws {
        var result: Result<Void, any Error>?
        var error: NSError?
        NSFileCoordinator(filePresenter: presenter).coordinate(writingItemAt: url, options: options, error: &error) { coordinatedURL in
            result = Result { try operation(coordinatedURL) }
        }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        try result.get()
    }
}
