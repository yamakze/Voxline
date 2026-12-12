import Foundation
import Observation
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
    public enum SaveOutcome: Equatable {
        case local, published, pendingPublication
    }
    public private(set) var openTasks: [UUID: Entry] = [:]

    public struct Entry: Identifiable, Equatable, Sendable {
        public let id: String
        public let taskID: UUID
        public let url: URL?
        public var task: ProcessingTask?
        public let error: String?
        public var title: String { task?.title ?? url?.deletingPathExtension().lastPathComponent ?? String(localized: "未命名任务", bundle: voxlineLocalizationBundle) }
    }

    public private(set) var sharedDocuments: SharedTaskDocuments?
    @ObservationIgnored private var workerRevision = UUID()
    public var protectedTaskID: UUID?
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
    private let asyncPublication: Bool
    @ObservationIgnored private var publicationWork: Task<Void, Never>?
    @ObservationIgnored private var immediatePublicationWork: Task<Void, Never>?
    @ObservationIgnored private var refreshGeneration = UUID()

    public init(tasksDirectory: URL, recentDocumentURLs: @escaping @MainActor () -> [URL] = { [] },
                noteRecentDocument: @escaping @MainActor (URL) -> Void = { _ in },
                forgetRecentDocument: @escaping @MainActor (URL) -> Void = { _ in },
                resourceCleanup: TaskResourceCleanup = .init(), sharedPublicationInterval: Duration = .seconds(60),
                asyncPublication: Bool = false) {
        self.tasksDirectory = tasksDirectory
        self.recentDocumentURLs = recentDocumentURLs
        self.noteRecentDocument = noteRecentDocument
        self.forgetRecentDocument = forgetRecentDocument
        self.resourceCleanup = resourceCleanup
        self.sharedPublicationInterval = sharedPublicationInterval
        self.asyncPublication = asyncPublication
        refreshImmediately()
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
        if sharedDocuments?.contains(fileURL) != true, openTasks[task.id]?.url != fileURL {
            noteRecentDocument(fileURL)
        }
        let entry = Entry(id: task.id.uuidString, taskID: task.id, url: fileURL, task: task, error: nil)
        openTasks[task.id] = entry
        let position = entries.firstIndex { $0.taskID == task.id || $0.url == fileURL } ?? 0
        entries.removeAll { $0.taskID == task.id || $0.url == fileURL }
        entries.insert(entry, at: min(position, entries.count))
    }

    public func defaultURL(for taskID: UUID) -> URL {
        (sharedDocuments?.directory ?? tasksDirectory).appendingPathComponent(taskID.uuidString).appendingPathExtension("voxline")
    }

    @discardableResult
    public func save(_ task: ProcessingTask, at url: URL? = nil, publishingImmediately: Bool = true) throws -> SaveOutcome {
        let targetURL = url ?? self.url(for: task.id) ?? defaultURL(for: task.id)
        let previousMedia = self.task(for: task.id)?.items.map(\.media)
        try persist(TaskDocumentCodec.encode(task), to: targetURL)
        return publishSavedTask(task, at: targetURL, previousMedia: previousMedia, publishingImmediately: publishingImmediately)
    }

    private func publishSavedTask(_ task: ProcessingTask, at targetURL: URL, previousMedia: [MediaIdentity?]?,
                                  publishingImmediately: Bool) -> SaveOutcome {
        register(task, at: targetURL)
        guard let documents = sharedDocuments, documents.contains(targetURL) else { return .local }
        if previousMedia != task.items.map(\.media) { onMediaSourcesSaved?(task) }
        if publishingImmediately {
            if asyncPublication && documents.savesCheckpointsLocally {
                scheduleImmediatePublication()
                return .pendingPublication
            }
            scheduleSharedPublication()
            do { try documents.publishCheckpoint(at: targetURL) }
            catch { return .pendingPublication }
        } else {
            scheduleSharedPublication()
        }
        return documents.pendingURLs.contains(targetURL.standardizedFileURL)
            ? .pendingPublication : .published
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
        guard var task = task(for: taskID),
              let index = task.items.firstIndex(where: { $0.id == original.id }),
              task.items[index] == original, item.id == original.id else { throw TaskValidationError.taskChanged }
        task.items[index] = item
        try save(task)
    }

    @discardableResult
    public func importOriginalSubtitles(_ selection: SubtitleImportSelection, taskID: UUID, comparedTo original: TaskMediaItem,
                                        replacingExisting: Bool = false) throws -> TaskMediaItem {
        guard protectedTaskID != taskID else { throw CheckpointError.workRunning }
        return try commitCheckpoint(taskID: taskID, publishingImmediately: true) { task in
            try task.importOriginalSubtitles(mediaID: original.id, entries: selection.entries, origin: selection.origin,
                comparedTo: original, replacingExisting: replacingExisting)
        }
    }

    @discardableResult
    public func useSpeechRecognition(taskID: UUID, comparedTo original: TaskMediaItem) throws -> TaskMediaItem {
        guard protectedTaskID != taskID else { throw CheckpointError.workRunning }
        return try commitCheckpoint(taskID: taskID, publishingImmediately: true) { task in
            try task.useSpeechRecognition(mediaID: original.id, comparedTo: original)
        }
    }

    /// Apply worker results to the latest published edits; publish only after the whole document is saved.
    @discardableResult
    public func commitCheckpoint<Result>(taskID: UUID, publishingImmediately: Bool = false, mutation: (inout ProcessingTask) throws -> Result) throws -> Result {
        guard var current = task(for: taskID) else { throw CheckpointError.taskUnavailable }
        let result = try mutation(&current)
        guard current.id == taskID else { throw TaskValidationError.taskChanged }
        try save(current, publishingImmediately: publishingImmediately)
        return result
    }

    /// UI edits and cancellation may arrive during encoding. Replay the mutation on the latest
    /// snapshot before committing. Only the atomic rename runs on the main actor for managed files.
    func commitWorkerCheckpoint<Result>(taskID: UUID, publishingImmediately: Bool,
                                        mutation: (inout ProcessingTask) throws -> Result) async throws -> Result {
        while let original = task(for: taskID), protectedTaskID == taskID {
            let revision = workerRevision
            var current = original
            let result = try mutation(&current)
            let target = url(for: taskID) ?? defaultURL(for: taskID)
            let managed = target.deletingLastPathComponent().standardizedFileURL.path == tasksDirectory.standardizedFileURL.path
                && sharedDocuments?.contains(target) != true
            let (data, staged) = try await Task.detached(priority: .userInitiated) { [current] in
                let data = try TaskDocumentCodec.encode(current)
                guard managed else { return (data, nil as URL?) }
                let directory = target.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let file = directory.appendingPathComponent(".\(UUID()).tmp")
                try data.write(to: file, options: .withoutOverwriting)
                return (data, file)
            }.value
            guard revision == workerRevision, protectedTaskID == taskID else {
                if let staged { try FileManager.default.removeItem(at: staged) }
                continue
            }
            if let staged {
                guard rename(staged.path, target.path) == 0 else {
                    let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    try FileManager.default.removeItem(at: staged)
                    throw error
                }
            } else {
                // External and shared documents retain their scoped/coordinated commit semantics.
                try persist(data, to: target)
            }
            _ = publishSavedTask(current, at: target, previousMedia: original.items.map(\.media),
                                 publishingImmediately: publishingImmediately)
            return result
        }
        throw CheckpointError.taskUnavailable
    }

    private func persist(_ data: Data, to url: URL) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        if let sharedDocuments, sharedDocuments.contains(url) {
            if sharedDocuments.savesCheckpointsLocally { try sharedDocuments.saveCheckpoint(data, to: url) }
            else { try sharedDocuments.writeValidated(data, to: url) }
        }
        else {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
    }

    private func cancelPendingPublications() {
        publicationWork?.cancel()
        publicationWork = nil
        immediatePublicationWork?.cancel()
        immediatePublicationWork = nil
    }

    /// Flushes actual pending documents; a failure leaves local recovery intact and visible.
    public func publishSharedCheckpoints() throws {
        guard let documents = sharedDocuments else { return }
        cancelPendingPublications()
        var firstFailure: (any Error)?
        for url in documents.pendingURLs {
            do { try documents.publishCheckpoint(at: url) }
            catch { if firstFailure == nil { firstFailure = error } }
        }
        // Each document retains its own error and recovery record; finish independent work first.
        if let firstFailure { throw firstFailure }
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

    private func scheduleImmediatePublication() {
        publicationWork?.cancel()
        publicationWork = nil
        immediatePublicationWork?.cancel()
        guard let documents = sharedDocuments, !documents.pendingURLs.isEmpty else { return }
        immediatePublicationWork = Task { [weak self, weak documents] in
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { return }
            guard let self, let documents, self.sharedDocuments === documents else { return }
            self.immediatePublicationWork = nil
            do { try await self.publishSharedCheckpointsAsync() }
            catch { return }
        }
    }

    private func scheduleSharedPublication() {
        guard publicationWork == nil, immediatePublicationWork == nil,
              let documents = sharedDocuments, !documents.pendingURLs.isEmpty else { return }
        let interval = sharedPublicationInterval
        publicationWork = Task { [weak self, weak documents] in
            do { try await Task.sleep(for: interval) }
            catch is CancellationError { return }
            catch { self?.libraryError = error.localizedDescription; return }
            guard let self, let documents, self.sharedDocuments === documents else { return }
            self.publicationWork = nil
            do { try await self.publishSharedCheckpointsAsync() }
            catch { return } // publishSharedCheckpointsAsync exposes the error; recovery is retained.
        }
    }

    public func delete(taskID: UUID) throws {
        guard let entry = entries.first(where: { $0.taskID == taskID }) else { throw CheckpointError.taskUnavailable }
        try delete(entryID: entry.id)
    }

    nonisolated private static func scanOtherTasks(
        excluding targetURL: URL,
        tasksDirectory: URL,
        sharedDirectory: URL?,
        knownURLs: [URL]
    ) throws -> (tasks: [ProcessingTask], warnings: [String], hasUndownloadedCloudTask: Bool) {
        let localFiles = try FileManager.default.contentsOfDirectory(at: tasksDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "voxline" }
        let sharedFiles = try sharedDirectory.map {
            try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
                .map(UbiquitousPath.logicalURL(for:))
                .filter { $0.pathExtension == "voxline" }
        } ?? []
        var checked: Set<URL> = [targetURL.resolvingSymlinksInPath().standardizedFileURL]
        var found: [ProcessingTask] = []
        var warnings: [String] = []
        var undownloaded = false
        for otherURL in knownURLs + localFiles + sharedFiles {
            let logical = UbiquitousPath.logicalURL(for: otherURL)
            guard checked.insert(logical.resolvingSymlinksInPath().standardizedFileURL).inserted else { continue }
            if case .placeholder = UbiquitousPath.presence(of: logical) {
                undownloaded = true
                continue
            }
            let access = logical.startAccessingSecurityScopedResource()
            defer { if access { logical.stopAccessingSecurityScopedResource() } }
            do {
                found.append(try TaskDocumentCodec.decode(Data(contentsOf: logical)))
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
        guard entry.task?.status != .running else { throw CheckpointError.workRunning }
        return (entry, url)
    }

    private func finishDeletionState(entry: Entry, url: URL, remainingOrder: [String]) {
        orderedEntryIDs = remainingOrder
        openTasks[entry.taskID] = nil
        entries.removeAll { $0.id == entry.id }
        forgetRecentDocument(url)
    }

    public func delete(entryID: String) throws {
        let (entry, url) = try deletionTarget(entryID: entryID)
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        if let sharedDocuments, sharedDocuments.contains(url), let task = entry.task {
            try sharedDocuments.publishCheckpoint(at: url)
            var current = try sharedDocuments.readTask(url, recordSnapshot: false)
            current.interruptRunningItems()
            guard current == task else { throw SharedDocumentError.changed }
        }
        var retainedTasks = entries.filter { $0.id != entryID }.compactMap(\.task)
        var cleanupWarnings: [String] = []
        var hasUndownloadedCloudTask = false
        if entry.task != nil {
            let scanned = try Self.scanOtherTasks(
                excluding: url, tasksDirectory: tasksDirectory, sharedDirectory: sharedDocuments?.directory,
                knownURLs: entries.compactMap(\.url) + recentDocumentURLs())
            retainedTasks.append(contentsOf: scanned.tasks)
            cleanupWarnings = scanned.warnings
            hasUndownloadedCloudTask = scanned.hasUndownloadedCloudTask
        }
        let remainingOrder = orderedEntryIDs.filter { $0 != entry.id }
        try JSONEncoder().encode(remainingOrder).write(to: orderURL, options: .atomic)
        if let sharedDocuments, sharedDocuments.contains(url) { try sharedDocuments.remove(url) }
        else { try FileManager.default.removeItem(at: url) }
        finishDeletionState(entry: entry, url: url, remainingOrder: remainingOrder)
        if let task = entry.task, cleanupWarnings.isEmpty, !hasUndownloadedCloudTask {
            cleanupWarnings = resourceCleanup.removeResources(of: task, retaining: retainedTasks)
        }
        if !cleanupWarnings.isEmpty { libraryError = TaskDeletionError.cleanupFailed(cleanupWarnings).localizedDescription }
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
            var current = try await documents.readTaskAsync(url, recordSnapshot: false)
            current.interruptRunningItems()
            guard current == task else { throw SharedDocumentError.changed }
        }
        var retainedTasks = entries.filter { $0.id != entryID }.compactMap(\.task)
        var cleanupWarnings: [String] = []
        var hasUndownloadedCloudTask = false
        if entry.task != nil {
            let tasksDir = tasksDirectory, sharedDir = documents?.directory
            let knownURLs = entries.compactMap(\.url) + recentDocumentURLs()
            let scanned = try await Task.detached(priority: .utility) {
                try Self.scanOtherTasks(excluding: url, tasksDirectory: tasksDir, sharedDirectory: sharedDir, knownURLs: knownURLs)
            }.value
            retainedTasks.append(contentsOf: scanned.tasks)
            cleanupWarnings = scanned.warnings
            hasUndownloadedCloudTask = scanned.hasUndownloadedCloudTask
        }
        let remainingOrder = orderedEntryIDs.filter { $0 != entry.id }
        let orderTarget = orderURL
        try await Task.detached(priority: .utility) {
            try JSONEncoder().encode(remainingOrder).write(to: orderTarget, options: .atomic)
        }.value
        if let documents, documents.contains(url) { try await documents.removeAsync(url) }
        else { try await Task.detached(priority: .utility) { try FileManager.default.removeItem(at: url) }.value }
        finishDeletionState(entry: entry, url: url, remainingOrder: remainingOrder)
        if let task = entry.task, cleanupWarnings.isEmpty, !hasUndownloadedCloudTask {
            let cleanup = resourceCleanup, retained = retainedTasks
            cleanupWarnings = await Task.detached(priority: .utility) { cleanup.removeResources(of: task, retaining: retained) }.value
        }
        if !cleanupWarnings.isEmpty { libraryError = TaskDeletionError.cleanupFailed(cleanupWarnings).localizedDescription }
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

    public func conflictVersions(taskID: UUID) throws -> [SharedTaskDocuments.Version] {
        let (documents, url) = try sharedTarget(for: taskID)
        return try documents.versions(at: url)
    }

    public func conflictVersionsAsync(taskID: UUID) async throws -> [SharedTaskDocuments.Version] {
        let (documents, url) = try sharedTarget(for: taskID)
        return try await documents.versionsAsync(at: url)
    }

    public func keepConflictVersion(_ versionID: UUID, taskID: UUID) throws {
        let (documents, url) = try sharedTarget(for: taskID)
        register(try documents.keepVersion(versionID, at: url), at: url)
        refreshImmediately()
    }

    public func keepConflictVersionAsync(_ versionID: UUID, taskID: UUID) async throws {
        let (documents, url) = try sharedTarget(for: taskID)
        register(try await documents.keepVersionAsync(versionID, at: url), at: url)
        await refresh()
    }

    private func attachSharedDocuments(_ documents: SharedTaskDocuments?, archivedURLs: Set<URL>, forgottenURLs: Set<URL>) {
        if !archivedURLs.isEmpty {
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

    public func connectSharedDocuments(_ documents: SharedTaskDocuments?) throws {
        var archived: Set<URL> = [], forgotten: Set<URL> = []
        if let documents {
            let knownURLs = Set(openTasks.values.compactMap(\.url) + recentDocumentURLs())
            (archived, forgotten) = try Self.archiveDuplicatedLocalTasks(
                sharedDirectory: documents.directory, pendingNames: documents.pendingURLs.map(\.lastPathComponent),
                tasksDirectory: tasksDirectory, backupsDirectory: backupsDirectory, knownURLs: knownURLs)
        }
        attachSharedDocuments(documents, archivedURLs: archived, forgottenURLs: forgotten)
        refreshImmediately()
        scheduleSharedPublication()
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
        var updated = entries
        for loaded in loadedResults {
            let key = loaded.url.standardizedFileURL
            let previous = previousByURL[key]
            let current = entries.first { $0.url?.standardizedFileURL == key }
            // A local edit or worker commit during I/O takes precedence over this earlier read.
            guard current == previous,
                  current?.taskID != protectedTaskID || protectedTaskID == nil else { continue }
            let entry: Entry
            switch loaded.result {
            case .success(let task):
                entry = Entry(id: task.id.uuidString, taskID: task.id, url: loaded.url, task: task, error: nil)
            case .failure(let error as CocoaError) where error.code == .fileReadNoSuchFile:
                if let current { openTasks[current.taskID] = nil }
                updated.removeAll { $0.url?.standardizedFileURL == key }
                continue
            case .failure(let error):
                entry = Entry(id: current?.id ?? loaded.url.absoluteString, taskID: current?.taskID ?? UUID(),
                              url: loaded.url, task: current?.task, error: error.localizedDescription)
            }
            guard entry != current else { continue }
            if let current { openTasks[current.taskID] = nil }
            updated.removeAll { $0.url?.standardizedFileURL == key || $0.taskID == entry.taskID }
            updated.append(entry)
        }
        if updated != entries { entries = sortedEntries(updated) }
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
            openTasks[entry.taskID] != nil || entry.taskID == protectedTaskID ||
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
            openTasks[entry.taskID] != nil || entry.taskID == protectedTaskID || entry.url.map { documents?.contains($0) == true } == true ||
                (previousByID[entry.taskID] != entry && entry.url.flatMap { previousByURL[$0] } != entry)
        }
        var seenIDs = Set(found.map(\.taskID))
        for entry in local.entries {
            let previous = previousByID[entry.taskID] ?? entry.url.flatMap { previousByURL[$0] }
            let current = currentByID[entry.taskID] ?? entry.url.flatMap { currentByURL[$0] }
            // An edit, deletion or worker commit after this refresh began wins over disk results.
            guard previous == current, entry.taskID != protectedTaskID,
                  seenIDs.insert(entry.taskID).inserted else { continue }
            found.append(entry)
        }
        if orderedEntryIDs == previousOrder, let order = local.order { orderedEntryIDs = order }
        if let error = local.error { libraryError = error }
        entries = sortedEntries(found)
    }

    private struct LocalDocuments: Sendable {
        var entries: [Entry] = []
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
                var task = try TaskDocumentCodec.decode(Data(contentsOf: url))
                task.interruptRunningItems()
                guard seenIDs.insert(task.id).inserted else { continue }
                result.entries.append(Entry(id: task.id.uuidString, taskID: task.id, url: url, task: task, error: nil))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile && !localURLs.contains(url) {
                continue // Deleted documents can remain in the system recent list.
            } catch {
                result.entries.append(Entry(id: url.absoluteString, taskID: UUID(), url: url, task: nil, error: error.localizedDescription))
            }
        }
        return result
    }

    private func refreshImmediately() {
        refreshGeneration = UUID()
        libraryError = nil
        var foundEntries: [Entry] = []
        var seenIDs = Set<UUID>()

        // Shared documents are reread on native change notifications; a local worker keeps its snapshot.
        if let sharedDocuments {
            let previousEntries = entries
            openTasks = openTasks.filter { id, entry in
                id == protectedTaskID || entry.url.map { !sharedDocuments.contains($0) } ?? true
            }
            do {
                let files = try FileManager.default.contentsOfDirectory(at: sharedDocuments.directory, includingPropertiesForKeys: nil)
                    .map(UbiquitousPath.logicalURL(for:))
                for url in Set(files + sharedDocuments.discoveredURLs + sharedDocuments.pendingURLs) where url.pathExtension == "voxline" {
                    if let protected = openTasks.values.first(where: { $0.url?.standardizedFileURL == url.standardizedFileURL && $0.taskID == protectedTaskID }) {
                        seenIDs.insert(protected.taskID); foundEntries.append(protected); continue
                    }
                    do {
                        var task = try sharedDocuments.readTask(url)
                        task.interruptRunningItems()
                        openTasks[task.id] = nil
                        guard seenIDs.insert(task.id).inserted else { continue }
                        foundEntries.append(Entry(id: task.id.uuidString, taskID: task.id, url: url, task: task, error: nil))
                    } catch {
                        let previous = previousEntries.first { $0.url?.standardizedFileURL == url.standardizedFileURL }
                        let id = previous?.taskID ?? UUID()
                        seenIDs.insert(id)
                        foundEntries.append(Entry(id: previous?.id ?? url.absoluteString, taskID: id, url: url,
                            task: previous?.task, error: error.localizedDescription))
                    }
                }
            } catch { libraryError = error.localizedDescription }
        }

        // 1. In-memory open tasks
        for (id, entry) in openTasks {
            guard !seenIDs.contains(id) else { continue }
            seenIDs.insert(id)
            foundEntries.append(entry)
        }

        let local = Self.localDocuments(tasksDirectory: tasksDirectory, recentURLs: recentDocumentURLs(),
            skipping: seenIDs, skippingURLs: Set(foundEntries.compactMap { $0.url?.standardizedFileURL }))
        foundEntries.append(contentsOf: local.entries)
        if let order = local.order { orderedEntryIDs = order }
        if let error = local.error { libraryError = error }

        entries = sortedEntries(foundEntries)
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
