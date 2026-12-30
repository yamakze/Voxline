import Foundation
import Observation
import OSLog
import VoxlineCore

@Observable
@MainActor
public final class TaskLibrary {
    public private(set) var entries: [Entry] = []
    private var libraryError: String?
    public var errorMessage: String? {
        if let failure = sharedDocuments?.publicationErrors.values.first {
            return String(localized: "iCloud 同步失败，已保留本地成果：\(failure.message)", bundle: voxlineLocalizationBundle)
        }
        return libraryError
    }
    public private(set) var openTasks: [UUID: Entry] = [:]

    public struct Entry: Identifiable, Equatable, Sendable {
        public let id: String
        public let taskID: UUID
        public let url: URL?
        public var task: ProcessingTask?
        public enum Failure: Equatable, Sendable {
            case downloadRequired, unreadable(String)

            init(_ error: any Error) {
                self = (error as? SharedDocumentError) == .downloadRequired ? .downloadRequired : .unreadable(error.localizedDescription)
            }
        }
        public let failure: Failure?
        public var error: String? {
            switch failure {
            case .downloadRequired: SharedDocumentError.downloadRequired.localizedDescription
            case .unreadable(let message): message
            case nil: nil
            }
        }
        public var title: String { task?.title ?? url?.deletingPathExtension().lastPathComponent ?? String(localized: "未命名任务", bundle: voxlineLocalizationBundle) }
    }

    public private(set) var sharedDocuments: SharedTaskDocuments?
    @ObservationIgnored private var workerRevision = UUID()
    public var protectedTaskID: UUID? {
        didSet {
            guard let oldValue, protectedTaskID == nil, let url = url(for: oldValue),
                  sharedDocuments?.contains(url) == true else { return }
            Task { await reloadSharedDocuments(at: [url]) }
        }
    }
    public var onMediaSourcesSaved: (@MainActor (ProcessingTask) -> Void)?

    public var backupsDirectory: URL { tasksDirectory.appendingPathComponent("Backups", isDirectory: true) }
    public let tasksDirectory: URL
    private var orderedEntryIDs: [String] = []
    private var orderURL: URL { tasksDirectory.appendingPathComponent("task-order.json") }
    private let recentDocumentURLs: @MainActor () -> [URL]
    private let noteRecentDocument: @MainActor (URL) -> Void
    private let forgetRecentDocument: @MainActor (URL) -> Void
    private let resourceCleanup: TaskResourceCleanup
    private let sharedPublicationInterval: Duration
    private let editPublicationInterval: Duration
    private enum PublicationPolicy { case immediate, edit, deferred }
    @ObservationIgnored private let journalStore: TaskJournalStore
    @ObservationIgnored private var publicationWork: Task<Void, Never>?
    @ObservationIgnored private var reclaimWork: Task<Void, Never>?
    @ObservationIgnored private var pendingReclaimIDs: Set<UUID> = []
    @ObservationIgnored private var refreshGeneration = UUID()
    private static let logger = Logger(subsystem: "dev.voxline.workflow", category: "TaskLibrary")

    public init(tasksDirectory: URL, recentDocumentURLs: @escaping @MainActor () -> [URL] = { [] },
                noteRecentDocument: @escaping @MainActor (URL) -> Void = { _ in },
                forgetRecentDocument: @escaping @MainActor (URL) -> Void = { _ in },
                resourceCleanup: TaskResourceCleanup = .init(),
                sharedPublicationInterval: Duration = .seconds(60),
                editPublicationInterval: Duration = .seconds(2),
                compactionInterval: Duration = .seconds(2)) {
        self.tasksDirectory = tasksDirectory
        self.recentDocumentURLs = recentDocumentURLs
        self.noteRecentDocument = noteRecentDocument
        self.forgetRecentDocument = forgetRecentDocument
        self.resourceCleanup = resourceCleanup
        self.sharedPublicationInterval = sharedPublicationInterval
        self.editPublicationInterval = editPublicationInterval
        journalStore = TaskJournalStore(tasksDirectory: tasksDirectory, compactionInterval: compactionInterval)
        let local = Self.localDocuments(tasksDirectory: tasksDirectory, recentURLs: recentDocumentURLs(),
                                        skipping: [], skippingURLs: [])
        orderedEntryIDs = local.order ?? []
        libraryError = local.error
        entries = sortedEntries(local.documents.map(\.entry))
        journalStore.taskProvider = { [weak self] taskID in
            guard let self, let task = self.task(for: taskID), let url = self.url(for: taskID) else { return nil }
            return (task, url)
        }
        journalStore.onCompactionError = { [weak self] in self?.libraryError = $0.localizedDescription }
        for (entry, recovery) in local.documents {
            if let recovery, let url = entry.url { journalStore.adoptRecovered(recovery, at: url) }
        }
    }

    public func task(for id: UUID) -> ProcessingTask? {
        if let entry = openTasks[id], let task = entry.task {
            return task
        }
        return entries.first(where: { $0.taskID == id })?.task
    }

    public func url(for id: UUID) -> URL? {
        openTasks[id]?.url ?? entries.first(where: { $0.taskID == id })?.url
    }

    public func register(_ task: ProcessingTask, at url: URL?) {
        if task.id == protectedTaskID { workerRevision = UUID() }
        let fileURL = url ?? defaultURL(for: task.id)
        journalStore.invalidateIfURLChanged(taskID: task.id, url: fileURL)
        if sharedDocuments?.contains(fileURL) != true, openTasks[task.id]?.url != fileURL {
            noteRecentDocument(fileURL)
        }
        let entry = Entry(id: task.id.uuidString, taskID: task.id, url: fileURL, task: task, failure: nil)
        openTasks[task.id] = entry
        let position = entries.firstIndex { $0.taskID == task.id || $0.url == fileURL } ?? 0
        entries.removeAll { $0.taskID == task.id || $0.url == fileURL }
        entries.insert(entry, at: min(position, entries.count))
    }

    public func defaultURL(for taskID: UUID) -> URL {
        (sharedDocuments?.directory ?? tasksDirectory).appendingPathComponent(taskID.uuidString).appendingPathExtension("voxline")
    }

    public func save(_ task: ProcessingTask, at url: URL? = nil, publishingImmediately: Bool = true) throws {
        try saveFullSnapshot(task, at: url, publication: publishingImmediately ? .immediate : .deferred)
    }

    private func saveFullSnapshot(_ task: ProcessingTask, at url: URL? = nil, publication: PublicationPolicy) throws {
        let targetURL = url ?? self.url(for: task.id) ?? defaultURL(for: task.id)
        let previous = self.task(for: task.id)
        try persistFullSnapshot(try TaskDocumentCodec.encode(task), task: task, to: targetURL)
        finishSavedTask(task, previous: previous, at: targetURL, publication: publication)
    }

    private func scheduleReclaimRemovedMedia(_ ids: Set<UUID>, excluding url: URL) {
        pendingReclaimIDs.formUnion(ids)
        reclaimWork?.cancel()
        reclaimWork = Task { [weak self] in
            guard let self else { return }
            let targetIDs = self.pendingReclaimIDs
            await self.reclaimRemovedMedia(targetIDs, excluding: url, reportErrors: false)
            if !Task.isCancelled { self.pendingReclaimIDs.subtract(targetIDs) }
        }
    }

    private func reclaimRemovedMedia(_ ids: Set<UUID>, excluding url: URL, reportErrors: Bool = true) async {
        let tasks = tasksDirectory, shared = sharedDocuments?.directory
        let known = entries.compactMap(\.url) + recentDocumentURLs()
        do {
            let scan = try await Task.detached(priority: .utility) {
                try Self.scanTasks(excluding: url, tasksDirectory: tasks, sharedDirectory: shared, knownURLs: known)
            }.value
            guard !Task.isCancelled else { return }
            guard !scan.hasUndownloadedCloudTask, scan.warnings.isEmpty else {
                if !scan.warnings.isEmpty {
                    let message = TaskDeletionError.cleanupFailed(scan.warnings).localizedDescription
                    if reportErrors { libraryError = message } else { Self.logger.warning("\(message)") }
                }
                return
            }
            let retained = scan.tasks + entries.compactMap(\.task)
            let cleanup = resourceCleanup
            let failures = await Task.detached(priority: .utility) {
                cleanup.removeResources(ids: ids, retaining: retained)
            }.value
            guard !Task.isCancelled else { return }
            if !failures.isEmpty {
                let message = TaskDeletionError.cleanupFailed(failures).localizedDescription
                if reportErrors { libraryError = message } else { Self.logger.error("\(message)") }
            }
        } catch {
            if error is CancellationError { return }
            if reportErrors { libraryError = error.localizedDescription }
            else { Self.logger.error("Background media reclaim failed: \(error.localizedDescription)") }
        }
    }

    private func finishSavedTask(_ task: ProcessingTask, previous: ProcessingTask?, at targetURL: URL,
                                 publication: PublicationPolicy) {
        register(task, at: targetURL)
        let sameMedia = previous?.items.elementsEqual(task.items, by: { $0.media == $1.media }) == true
        if let documents = sharedDocuments, documents.contains(targetURL) {
            if !sameMedia { onMediaSourcesSaved?(task) }
            if documents.savesCheckpointsLocally { scheduleSharedPublication(policy: publication) }
        }
        guard let previous, !sameMedia || !previous.items.elementsEqual(task.items, by: { $0.id == $1.id }) else { return }
        let byID = Dictionary(uniqueKeysWithValues: task.items.lazy.map { ($0.id, $0) })
        let removed = Set(previous.items.compactMap { item -> UUID? in
            guard let next = byID[item.id] else { return item.id }
            return item.media != nil && next.media != item.media ? item.id : nil
        })
        if !removed.isEmpty { scheduleReclaimRemovedMedia(removed, excluding: targetURL) }
    }

    /// After a failed worker commit the interrupted state must remain visible even if the snapshot also fails.
    func interruptWorker(taskID: UUID) throws {
        guard var interrupted = task(for: taskID) else { return }
        interrupted.interruptRunningItems()
        do { try save(interrupted) }
        catch {
            register(interrupted, at: url(for: taskID))
            throw error
        }
    }

    /// Triggers original media upload after a local re-association even when the document identity did not change.
    public func notifyMediaAssociated(taskID: UUID) {
        guard let documents = sharedDocuments,
              let url = url(for: taskID), documents.contains(url),
              let task = task(for: taskID) else { return }
        onMediaSourcesSaved?(task)
    }

    /// Editing views keep their draft until this validated, atomic save succeeds.
    public func updateItem(_ item: TaskMediaItem, taskID: UUID, comparedTo original: TaskMediaItem) throws {
        guard let previous = task(for: taskID),
              let index = previous.items.firstIndex(where: { $0.id == original.id }),
              previous.items[index] == original, item.id == original.id else { throw TaskValidationError.taskChanged }
        var updated = previous
        updated.items[index] = item
        try commitIncremental(taskID: taskID, previous: previous, updated: updated, publication: .edit)
    }

    @discardableResult
    public func importOriginalSubtitles(_ selection: SubtitleImportSelection, taskID: UUID, comparedTo original: TaskMediaItem,
                                        replacingExisting: Bool = false) throws -> TaskMediaItem {
        guard protectedTaskID != taskID else { throw CheckpointError.workRunning }
        guard var current = task(for: taskID) else { throw CheckpointError.taskUnavailable }
        let item = try current.importOriginalSubtitles(mediaID: original.id, entries: selection.entries, origin: selection.origin,
            comparedTo: original, replacingExisting: replacingExisting)
        try saveFullSnapshot(current, publication: .immediate)
        return item
    }

    @discardableResult
    public func useSpeechRecognition(taskID: UUID, comparedTo original: TaskMediaItem) throws -> TaskMediaItem {
        guard protectedTaskID != taskID else { throw CheckpointError.workRunning }
        guard var current = task(for: taskID) else { throw CheckpointError.taskUnavailable }
        let item = try current.useSpeechRecognition(mediaID: original.id, comparedTo: original)
        try saveFullSnapshot(current, publication: .immediate)
        return item
    }

    /// Apply worker results to the latest published edits; publish only after the delta or snapshot is durable.
    @discardableResult
    public func commitCheckpoint<Result>(taskID: UUID, publishingImmediately: Bool = false, mutation: (inout ProcessingTask) throws -> Result) throws -> Result {
        guard let previous = task(for: taskID) else { throw CheckpointError.taskUnavailable }
        var current = previous
        let result = try mutation(&current)
        guard current.id == taskID else { throw TaskValidationError.taskChanged }
        try commitIncremental(taskID: taskID, previous: previous, updated: current,
                              publication: publishingImmediately ? .immediate : .deferred)
        return result
    }

    private enum PersistencePlan {
        case empty
        case sharedDelta(SharedTaskDocuments, TaskDocumentDelta)
        case localDelta(journalURL: URL, baseDigest: String, nextSeq: UInt64, delta: TaskDocumentDelta)
        case fullSnapshot(managedLocal: Bool)
    }

    private func planPersistence(from previous: ProcessingTask, to updated: ProcessingTask,
                                 taskID: UUID, at targetURL: URL) throws -> PersistencePlan {
        guard let delta = TaskDocumentDelta.diff(from: previous, to: updated) else {
            let isShared = sharedDocuments?.contains(targetURL) == true
            return .fullSnapshot(managedLocal: !isShared && journalStore.journalURL(for: targetURL) != nil)
        }
        if delta.isEmpty { return .empty }
        if let documents = sharedDocuments, documents.contains(targetURL) {
            guard documents.savesCheckpointsLocally else { return .fullSnapshot(managedLocal: false) }
            try updated.validate()
            return .sharedDelta(documents, delta)
        }
        if let target = try journalStore.prepareDelta(taskID: taskID, at: targetURL) {
            try updated.validate()
            return .localDelta(journalURL: target.journalURL, baseDigest: target.baseDigest, nextSeq: target.nextSeq, delta: delta)
        }
        return .fullSnapshot(managedLocal: false)
    }

    private func commitIncremental(taskID: UUID, previous: ProcessingTask, updated: ProcessingTask, publication: PublicationPolicy) throws {
        let targetURL = self.url(for: taskID) ?? defaultURL(for: taskID)
        switch try planPersistence(from: previous, to: updated, taskID: taskID, at: targetURL) {
        case .empty:
            break
        case .sharedDelta(let documents, let delta):
            try documents.saveDeltaCheckpoint(from: previous, to: updated, delta: delta, at: targetURL)
        case .localDelta(let journalURL, let baseDigest, let nextSeq, let delta):
            let line = try TaskJournal.encodeDeltaLine(delta, seq: nextSeq)
            try journalStore.appendDelta(line, taskID: taskID, url: targetURL, journalURL: journalURL, baseDigest: baseDigest, seq: nextSeq)
        case .fullSnapshot:
            try persistFullSnapshot(try TaskDocumentCodec.encode(updated), task: updated, to: targetURL)
        }
        finishSavedTask(updated, previous: previous, at: targetURL, publication: publication)
    }

    /// UI edits and cancellation may arrive during background encoding. Replay the mutation on the latest
    /// snapshot before committing. Storage format is driven purely by structural diff, independent of publish timing.
    func commitWorkerCheckpoint<Result>(taskID: UUID, publishingImmediately: Bool,
                                        mutation: (inout ProcessingTask) throws -> Result) async throws -> Result {
        let publication: PublicationPolicy = publishingImmediately ? .immediate : .deferred
        while let original = task(for: taskID), protectedTaskID == taskID {
            let revision = workerRevision
            var current = original
            let result = try mutation(&current)
            let targetURL = url(for: taskID) ?? defaultURL(for: taskID)
            switch try planPersistence(from: original, to: current, taskID: taskID, at: targetURL) {
            case .empty:
                break
            case .sharedDelta(let documents, let delta):
                try documents.saveDeltaCheckpoint(from: original, to: current, delta: delta, at: targetURL)
            case .localDelta(let journalURL, let baseDigest, let proposedSeq, let delta):
                let line = try await Task.detached(priority: .userInitiated) {
                    try TaskJournal.encodeDeltaLine(delta, seq: proposedSeq)
                }.value
                guard revision == workerRevision, protectedTaskID == taskID,
                      journalStore.matchesPrepared(taskID: taskID, url: targetURL, baseDigest: baseDigest, nextSeq: proposedSeq) else {
                    continue
                }
                try journalStore.appendDelta(line, taskID: taskID, url: targetURL, journalURL: journalURL, baseDigest: baseDigest, seq: proposedSeq)
            case .fullSnapshot(let managedLocal):
                if managedLocal {
                    let (staged, digest) = try await Task.detached(priority: .userInitiated) { [current] in
                        try TaskJournal.stageSnapshot(current, alongside: targetURL)
                    }.value
                    guard revision == workerRevision, protectedTaskID == taskID else {
                        try? FileManager.default.removeItem(at: staged)
                        continue
                    }
                    try journalStore.commitStagedSnapshot(stagedURL: staged, digest: digest, taskID: taskID, url: targetURL)
                } else {
                    let data = try await Task.detached(priority: .userInitiated) { [current] in
                        try TaskDocumentCodec.encode(current)
                    }.value
                    guard revision == workerRevision, protectedTaskID == taskID else { continue }
                    try persistFullSnapshot(data, task: current, to: targetURL)
                }
            }
            finishSavedTask(current, previous: original, at: targetURL, publication: publication)
            return result
        }
        throw CheckpointError.taskUnavailable
    }

    /// Compact pending local delta journals into their canonical `.voxline` snapshots.
    public func flushPendingWrites(taskID: UUID? = nil) async throws {
        try await journalStore.flush(taskID: taskID)
    }

    /// Synchronous best-effort compaction for application termination hooks.
    public func flushPendingWritesSync(taskID: UUID? = nil) {
        journalStore.flushSync(taskID: taskID)
    }

    /// Compact local delta journals and publish pending shared checkpoints.
    public func flushAndPublish(taskID: UUID? = nil) async throws {
        var firstFailure: (any Error)?
        do { try await flushPendingWrites(taskID: taskID) }
        catch { firstFailure = error }
        do { try await publishSharedCheckpointsAsync() }
        catch { if firstFailure == nil { firstFailure = error } }
        if let firstFailure { throw firstFailure }
    }

    /// Lifecycle flush for backgrounding and view dismissal; logs and surfaces local compaction errors
    /// while SharedTaskDocuments exposes cloud publication errors independently.
    public func persistPendingChanges(taskID: UUID? = nil) async {
        do {
            try await flushPendingWrites(taskID: taskID)
        } catch is CancellationError {
            return
        } catch {
            Self.logger.error("Lifecycle journal compaction failed: \(error.localizedDescription)")
            libraryError = error.localizedDescription
        }
        do {
            try await publishSharedCheckpointsAsync()
        } catch is CancellationError {
            return
        } catch {
            Self.logger.error("Lifecycle shared publication failed: \(error.localizedDescription)")
        }
    }

    private func persistFullSnapshot(_ data: Data, task: ProcessingTask, to url: URL) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        if let sharedDocuments, sharedDocuments.contains(url) {
            if sharedDocuments.savesCheckpointsLocally { try sharedDocuments.saveCheckpoint(data, task: task, to: url) }
            else { try sharedDocuments.writeValidated(data, to: url) }
        } else {
            try journalStore.commitFullSnapshot(data, taskID: task.id, url: url)
        }
    }

    private func cancelPendingPublications() {
        publicationWork?.cancel()
        publicationWork = nil
    }

    /// Off-main-actor publication used by UI saves, timers, and processing queues.
    public func publishSharedCheckpointsAsync() async throws {
        guard let documents = sharedDocuments else { return }
        cancelPendingPublications()
        var firstFailure: (any Error)?
        for url in documents.pendingURLs {
            guard sharedDocuments === documents else { return }
            do { try await documents.publishCheckpointAsync(at: url) }
            catch { if firstFailure == nil { firstFailure = error } }
        }
        if let firstFailure { throw firstFailure }
    }

    private func scheduleSharedPublication(policy: PublicationPolicy = .deferred) {
        if policy == .immediate || policy == .edit { cancelPendingPublications() }
        guard publicationWork == nil, let documents = sharedDocuments, !documents.pendingURLs.isEmpty else { return }
        let interval: Duration = switch policy {
        case .immediate: .milliseconds(50)
        case .edit: editPublicationInterval
        case .deferred: sharedPublicationInterval
        }
        publicationWork = Task { [weak self, weak documents] in
            do { try await Task.sleep(for: interval) }
            catch is CancellationError { return }
            catch { self?.libraryError = error.localizedDescription; return }
            guard !Task.isCancelled, let self, let documents, self.sharedDocuments === documents else { return }
            self.publicationWork = nil
            do { try await self.publishSharedCheckpointsAsync() }
            catch { return } // publishSharedCheckpointsAsync exposes the error; recovery is retained.
        }
    }

    struct StorageTaskContext: Sendable {
        let tasksDirectory: URL
        let sharedDirectory: URL?
        let knownURLs: [URL]
        let inMemoryTasks: [ProcessingTask]
        let protectedTaskID: UUID?
    }

    func storageScanContext() -> StorageTaskContext {
        var byID: [UUID: ProcessingTask] = [:]
        for entry in entries {
            if let task = entry.task { byID[task.id] = task }
        }
        for (id, entry) in openTasks {
            if let task = entry.task { byID[id] = task }
        }
        let known = entries.compactMap(\.url) + openTasks.values.compactMap(\.url) + recentDocumentURLs()
        return StorageTaskContext(
            tasksDirectory: tasksDirectory,
            sharedDirectory: sharedDocuments?.directory,
            knownURLs: known,
            inMemoryTasks: Array(byID.values),
            protectedTaskID: protectedTaskID
        )
    }

    nonisolated static func scanTasks(
        excluding targetURL: URL? = nil,
        tasksDirectory: URL,
        sharedDirectory: URL?,
        knownURLs: [URL]
    ) throws -> (tasks: [ProcessingTask], warnings: [String], hasUndownloadedCloudTask: Bool) {
        let localFiles: [URL]
        do {
            localFiles = try FileManager.default.contentsOfDirectory(at: tasksDirectory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "voxline" }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            localFiles = []
        }
        let sharedFiles = try sharedDirectory.map {
            try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
                .map(UbiquitousPath.logicalURL(for:))
                .filter { $0.pathExtension == "voxline" }
        } ?? []
        var checked: Set<URL> = targetURL.map { [$0.resolvingSymlinksInPath().standardizedFileURL] } ?? []
        var found: [ProcessingTask] = []
        var warnings: [String] = []
        var undownloaded = false
        for otherURL in knownURLs + localFiles + sharedFiles {
            try Task.checkCancellation()
            let logical = UbiquitousPath.logicalURL(for: otherURL)
            guard checked.insert(logical.resolvingSymlinksInPath().standardizedFileURL).inserted else { continue }
            if case .placeholder = UbiquitousPath.presence(of: logical) {
                undownloaded = true
                continue
            }
            let access = logical.startAccessingSecurityScopedResource()
            defer { if access { logical.stopAccessingSecurityScopedResource() } }
            do {
                if let journal = TaskJournalStore.journalURL(for: logical, tasksDirectory: tasksDirectory) {
                    found.append(try TaskJournal.recover(snapshotURL: logical, journalURL: journal, cleanStaleJournal: false).task)
                } else {
                    found.append(try TaskDocumentCodec.decode(Data(contentsOf: logical)))
                }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile { continue }
            catch SharedDocumentError.downloadRequired { undownloaded = true }
            catch { warnings.append("\(logical.path)：\(error.localizedDescription)") }
        }
        return (found, warnings, undownloaded)
    }

    private func deletionTarget(entryID: String) throws -> (entry: Entry, url: URL) {
        guard let entry = entries.first(where: { $0.id == entryID }), let url = entry.url else {
            throw CheckpointError.taskUnavailable
        }
        guard protectedTaskID != entry.taskID, entry.task?.status != .running else { throw CheckpointError.workRunning }
        return (entry, url)
    }

    private func finishDeletionState(entry: Entry, url: URL, remainingOrder: [String]) {
        orderedEntryIDs = remainingOrder
        openTasks[entry.taskID] = nil
        entries.removeAll { $0.id == entry.id }
        forgetRecentDocument(url)
    }

    public func deleteAsync(taskID: UUID) async throws {
        guard let entry = entries.first(where: { $0.taskID == taskID }) else { throw CheckpointError.taskUnavailable }
        try await deleteAsync(entryID: entry.id)
    }

    /// Off-main-actor deletion keeping reference scanning, cloud deletion, and cache cleanup off the UI thread.
    public func deleteAsync(entryID: String) async throws {
        let (entry, url) = try deletionTarget(entryID: entryID)
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let documents = sharedDocuments
        if let documents, documents.contains(url), let task = entry.task {
            try await documents.publishCheckpointAsync(at: url)
            let current = try await documents.readTaskAsync(url, recordSnapshot: false)
            guard current == task else { throw SharedDocumentError.changed }
        }
        let remainingOrder = orderedEntryIDs.filter { $0 != entry.id }
        let orderTarget = orderURL
        try await Task.detached(priority: .utility) {
            try JSONEncoder().encode(remainingOrder).write(to: orderTarget, options: .atomic)
        }.value
        await journalStore.cancelAndClear(taskID: entry.taskID, url: url)
        let journal = journalStore.journalURL(for: url)
        if let documents, documents.contains(url) { try await documents.removeAsync(url) }
        else {
            try await Task.detached(priority: .utility) {
                try FileManager.default.removeItem(at: url)
                if let journal, FileManager.default.fileExists(atPath: journal.path) {
                    try? FileManager.default.removeItem(at: journal)
                }
            }.value
        }
        finishDeletionState(entry: entry, url: url, remainingOrder: remainingOrder)
        if let task = entry.task { await reclaimRemovedMedia(Set(task.items.map(\.id)), excluding: url) }
    }

    /// Persist list order separately from immutable processing results.
    public func move(entryID: String, to destinationID: String) throws {
        guard let from = entries.firstIndex(where: { $0.id == entryID }),
              let to = entries.firstIndex(where: { $0.id == destinationID }) else { throw CheckpointError.taskUnavailable }
        guard entryID != destinationID else { return }
        var reordered = entries
        let entry = reordered.remove(at: from)
        reordered.insert(entry, at: to)
        try reorder(entryIDs: reordered.map(\.id))
    }

    public func reorder(entryIDs: [String]) throws {
        guard entryIDs.count == entries.count, Set(entryIDs) == Set(entries.map(\.id)) else {
            throw TaskValidationError.taskChanged
        }
        let current = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let reordered = try entryIDs.map { id in
            guard let entry = current[id] else { throw TaskValidationError.taskChanged }
            return entry
        }
        try JSONEncoder().encode(entryIDs).write(to: orderURL, options: .atomic)
        orderedEntryIDs = entryIDs
        entries = reordered
    }

    @discardableResult
    public func saveRecoveryCopy(_ draft: ProcessingTask) throws -> ProcessingTask {
        let copy = try draft.duplicated()
        try save(copy, at: defaultURL(for: copy.id))
        return copy
    }

    private func sharedTarget(for taskID: UUID) throws -> (documents: SharedTaskDocuments, url: URL) {
        guard protectedTaskID != taskID else { throw SharedDocumentError.busy }
        guard let documents = sharedDocuments, let url = url(for: taskID), documents.contains(url) else {
            throw SharedDocumentError.missingFolder
        }
        return (documents, url)
    }

    public func conflictVersionsAsync(taskID: UUID) async throws -> [SharedTaskDocuments.Version] {
        let (documents, url) = try sharedTarget(for: taskID)
        return try await documents.versionsAsync(at: url)
    }

    public func keepConflictVersionAsync(_ versionID: UUID, taskID: UUID) async throws {
        let (documents, url) = try sharedTarget(for: taskID)
        register(try await documents.keepVersionAsync(versionID, at: url), at: url)
        await refresh()
    }

    private func attachSharedDocuments(_ documents: SharedTaskDocuments?, archivedURLs: Set<URL>, forgottenURLs: Set<URL>) {
        if !archivedURLs.isEmpty {
            journalStore.forgetArchivedSnapshots(archivedURLs)
            openTasks = openTasks.filter { $0.value.url.map { !archivedURLs.contains($0.resolvingSymlinksInPath().standardizedFileURL) } ?? true }
        }
        for original in forgottenURLs { forgetRecentDocument(original) }
        cancelPendingPublications()
        if let previous = sharedDocuments {
            openTasks = openTasks.filter { $0.value.url.map { !previous.contains($0) } ?? true }
        }
        sharedDocuments = documents
    }

    public func connectSharedDocumentsAsync(_ documents: SharedTaskDocuments?) async throws {
        try await flushPendingWrites()
        var archived: Set<URL> = [], forgotten: Set<URL> = []
        if let documents {
            let knownURLs = Set(openTasks.values.compactMap(\.url) + recentDocumentURLs())
            let tasksDir = tasksDirectory, backupsDir = backupsDirectory
            let sharedDir = documents.directory, pendingNames = documents.pendingURLs.map(\.lastPathComponent)
            (archived, forgotten) = try await Task.detached(priority: .utility) {
                try Self.archiveDuplicatedLocalTasks(sharedDirectory: sharedDir, pendingNames: pendingNames,
                    tasksDirectory: tasksDir, backupsDirectory: backupsDir, knownURLs: knownURLs)
            }.value
        }
        attachSharedDocuments(documents, archivedURLs: archived, forgottenURLs: forgotten)
        await refresh()
        scheduleSharedPublication()
    }

    nonisolated private static func archiveDuplicatedLocalTasks(sharedDirectory: URL, pendingNames: [String],
                                                                tasksDirectory: URL, backupsDirectory: URL,
                                                                knownURLs: Set<URL>) throws -> (archived: Set<URL>, forgotten: Set<URL>) {
        let sharedNames = Set(try FileManager.default.contentsOfDirectory(at: sharedDirectory, includingPropertiesForKeys: nil)
            .map(UbiquitousPath.logicalURL(for:))
            .filter { $0.pathExtension == "voxline" }.map(\.lastPathComponent) + pendingNames)
        let sharedIDs = Set(sharedNames.compactMap { UUID(uuidString: ($0 as NSString).deletingPathExtension) })
        try FileManager.default.createDirectory(at: tasksDirectory, withIntermediateDirectories: true)
        let localFiles = try FileManager.default.contentsOfDirectory(at: tasksDirectory, includingPropertiesForKeys: nil)
        let knownByCanonicalURL = Dictionary(grouping: knownURLs) { $0.resolvingSymlinksInPath().standardizedFileURL }
        var archivedURLs = Set<URL>()
        var forgottenURLs = Set<URL>()
        for url in localFiles where url.pathExtension == "voxline" {
            let id: UUID
            do { id = try TaskDocumentCodec.decode(Data(contentsOf: url)).id }
            catch { continue }
            guard sharedIDs.contains(id) else { continue }
            let taskBackups = backupsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: taskBackups, withIntermediateDirectories: true)
            let backup = taskBackups.appendingPathComponent(UUID().uuidString).appendingPathExtension("voxline")
            let canonical = url.resolvingSymlinksInPath().standardizedFileURL
            try FileManager.default.moveItem(at: url, to: backup)
            archivedURLs.insert(canonical)
            forgottenURLs.formUnion(knownByCanonicalURL[canonical] ?? [])
            forgottenURLs.insert(url)
        }
        // Also detach external recent documents whose task ID is already managed in the shared folder.
        let sharedCanonicalDir = sharedDirectory.resolvingSymlinksInPath().standardizedFileURL
        for url in knownURLs where url.pathExtension == "voxline" {
            let canonical = url.resolvingSymlinksInPath().standardizedFileURL
            guard !archivedURLs.contains(canonical),
                  canonical.deletingLastPathComponent() != sharedCanonicalDir else { continue }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let id = try? TaskDocumentCodec.decode(Data(contentsOf: url)).id,
                  sharedIDs.contains(id) else { continue }
            archivedURLs.insert(canonical)
            forgottenURLs.formUnion(knownByCanonicalURL[canonical] ?? [])
            forgottenURLs.insert(url)
        }
        return (archivedURLs, forgottenURLs)
    }

    /// Only native-notified shared files are reloaded concurrently off the main actor.
    func reloadSharedDocuments(at urls: Set<URL>) async {
        guard let documents = sharedDocuments else { return }
        let previousByURL = Dictionary(entries.compactMap { entry in
            entry.url.map { ($0.standardizedFileURL, entry) }
        }, uniquingKeysWith: { first, _ in first })
        let candidates = urls.sorted(by: { $0.path < $1.path }).filter { url in
            guard documents.contains(url) else { return false }
            let previous = previousByURL[url.standardizedFileURL]
            return previous?.taskID != protectedTaskID || protectedTaskID == nil
        }
        guard !candidates.isEmpty else { return }
        let loadedResults = await documents.loadTasks(candidates)
        guard sharedDocuments === documents else { return }
        let currentByURL = Dictionary(entries.compactMap { entry in
            entry.url.map { ($0.standardizedFileURL, entry) }
        }, uniquingKeysWith: { first, _ in first })
        var removed = Set<URL>()
        var replacements: [UUID: Entry] = [:]
        for loaded in loadedResults {
            let key = loaded.url.standardizedFileURL
            let previous = previousByURL[key]
            let current = currentByURL[key]
            // A local edit or worker commit during I/O takes precedence over this earlier read.
            guard current == previous,
                  current?.taskID != protectedTaskID || protectedTaskID == nil else { continue }
            let entry: Entry
            switch loaded.result {
            case .success(let task):
                entry = Entry(id: task.id.uuidString, taskID: task.id, url: loaded.url, task: task, failure: nil)
            case .failure(let error as CocoaError) where error.code == .fileReadNoSuchFile:
                if let current { openTasks[current.taskID] = nil }
                removed.insert(key)
                continue
            case .failure(let error):
                entry = Entry(id: current?.id ?? loaded.url.absoluteString, taskID: current?.taskID ?? UUID(),
                              url: loaded.url, task: current?.task, failure: .init(error))
            }
            guard entry != current else { continue }
            if let current { openTasks[current.taskID] = nil }
            removed.insert(key)
            // A migrated task may still have a local open-document URL under the same UUID.
            openTasks[entry.taskID] = nil
            replacements[entry.taskID] = entry
        }
        guard !removed.isEmpty else { return }
        let retained = entries.filter {
            replacements[$0.taskID] == nil && $0.url.map { removed.contains($0.standardizedFileURL) } != true
        }
        entries = sortedEntries(retained + replacements.values)
    }

    /// Explicit page refreshes read local documents in the background and reuse native shared reloads.
    public func refresh() async {
        let generation = UUID()
        refreshGeneration = generation
        let documents = sharedDocuments
        let previousEntries = entries
        let previousOrder = orderedEntryIDs
        libraryError = nil
        if let documents {
            let directory = documents.directory
            do {
                let files = try await Task.detached(priority: .utility) {
                    try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                        .map(UbiquitousPath.logicalURL(for:))
                }.value
                guard refreshGeneration == generation, sharedDocuments === documents else { return }
                let existing = entries.compactMap(\.url).filter { documents.contains($0) }
                let urls = Set(files + existing + documents.discoveredURLs + documents.pendingURLs)
                    .filter { documents.contains($0) }
                await reloadSharedDocuments(at: urls)
            } catch {
                guard refreshGeneration == generation, sharedDocuments === documents else { return }
                libraryError = error.localizedDescription
            }
        }
        guard refreshGeneration == generation, sharedDocuments === documents else { return }
        let tasksDirectory = tasksDirectory
        let recentURLs = recentDocumentURLs().filter { documents?.contains($0) != true }
        let retainedEntries = entries.filter { entry in
            journalStore.hasPendingChanges(entry.taskID) || openTasks[entry.taskID] != nil || entry.taskID == protectedTaskID ||
                entry.url.map { documents?.contains($0) == true } == true
        }
        let retained = Set(retainedEntries.map(\.taskID))
        let retainedURLs = Set(retainedEntries.compactMap { $0.url?.standardizedFileURL })
        let local = await Task.detached(priority: .utility) {
            Self.localDocuments(tasksDirectory: tasksDirectory, recentURLs: recentURLs,
                skipping: retained, skippingURLs: retainedURLs)
        }.value
        guard !Task.isCancelled, refreshGeneration == generation, sharedDocuments === documents else { return }
        let previousByID = Dictionary(previousEntries.map { ($0.taskID, $0) }, uniquingKeysWith: { first, _ in first })
        let previousByURL = Dictionary(previousEntries.compactMap { entry in entry.url.map { ($0, entry) } }, uniquingKeysWith: { first, _ in first })
        let currentByID = Dictionary(entries.map { ($0.taskID, $0) }, uniquingKeysWith: { first, _ in first })
        let currentByURL = Dictionary(entries.compactMap { entry in entry.url.map { ($0, entry) } }, uniquingKeysWith: { first, _ in first })
        var found = entries.filter { entry in
            retained.contains(entry.taskID) || openTasks[entry.taskID] != nil || entry.taskID == protectedTaskID ||
                entry.url.map { documents?.contains($0) == true } == true ||
                (previousByID[entry.taskID] != entry && entry.url.flatMap { previousByURL[$0] } != entry)
        }
        var seenIDs = Set(found.map(\.taskID))
        for (entry, recovery) in local.documents {
            let previous = previousByID[entry.taskID] ?? entry.url.flatMap { previousByURL[$0] }
            let current = currentByID[entry.taskID] ?? entry.url.flatMap { currentByURL[$0] }
            // An edit, deletion or worker commit after this refresh began wins over disk results.
            guard previous == current, entry.taskID != protectedTaskID,
                  seenIDs.insert(entry.taskID).inserted else { continue }
            found.append(entry)
            if let recovery, let url = entry.url { journalStore.adoptRecovered(recovery, at: url) }
        }
        if orderedEntryIDs == previousOrder, let order = local.order { orderedEntryIDs = order }
        if let error = local.error { libraryError = error }
        entries = sortedEntries(found)
    }

    private struct LocalDocuments: Sendable {
        var documents: [(entry: Entry, recovery: TaskJournal.RecoveryResult?)] = []
        var order: [String]?
        var error: String?
    }

    nonisolated private static func localDocuments(tasksDirectory: URL, recentURLs: [URL], skipping: Set<UUID>,
                                                   skippingURLs: Set<URL>) -> LocalDocuments {
        var result = LocalDocuments()
        let orderURL = tasksDirectory.appendingPathComponent("task-order.json")
        do {
            result.order = FileManager.default.fileExists(atPath: orderURL.path)
                ? try JSONDecoder().decode([String].self, from: Data(contentsOf: orderURL)) : []
        } catch { result.error = String(localized: "任务顺序读取失败：\(error.localizedDescription)", bundle: voxlineLocalizationBundle) }
        var localURLs: [URL] = []
        do {
            try FileManager.default.createDirectory(at: tasksDirectory, withIntermediateDirectories: true)
            localURLs = try FileManager.default.contentsOfDirectory(at: tasksDirectory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "voxline" }
        } catch { result.error = error.localizedDescription }
        var seenIDs = skipping
        var seenURLs = skippingURLs
        for url in localURLs + recentURLs {
            guard seenURLs.insert(url.standardizedFileURL).inserted else { continue }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let recovery = try TaskJournalStore.journalURL(for: url, tasksDirectory: tasksDirectory).map {
                    try TaskJournal.recover(snapshotURL: url, journalURL: $0)
                }
                var task = try recovery?.task ?? TaskDocumentCodec.decode(Data(contentsOf: url))
                guard seenIDs.insert(task.id).inserted else { continue }
                task.interruptRunningItems()
                let entry = Entry(id: task.id.uuidString, taskID: task.id, url: url, task: task, failure: nil)
                result.documents.append((entry, recovery))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile && !localURLs.contains(url) {
                continue // Deleted documents can remain in the system recent list.
            } catch {
                result.documents.append((Entry(id: url.absoluteString, taskID: UUID(), url: url, task: nil, failure: .init(error)), nil))
            }
        }
        return result
    }

    private func sortedEntries(_ candidates: [Entry]) -> [Entry] {
        let positions = Dictionary(orderedEntryIDs.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        return candidates.sorted {
            let left = positions[$0.id]
            let right = positions[$1.id]
            if left != right { return (left ?? -1) < (right ?? -1) }
            if $0.task?.startedAt != $1.task?.startedAt {
                return ($0.task?.startedAt ?? .distantPast) > ($1.task?.startedAt ?? .distantPast)
            }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }
}
