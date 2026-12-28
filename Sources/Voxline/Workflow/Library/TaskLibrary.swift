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
    private let compactionInterval: Duration
    private enum PublicationPolicy { case immediate, edit, deferred }
    private struct JournalState {
        let url: URL
        let journalURL: URL
        var baseDigest: String
        var lastSeq: UInt64
        var entryCount: Int
        var approxBytes: Int
        var pendingTrailingLines: [(seq: UInt64, line: Data)] = []
        var isCompacting = false
    }
    @ObservationIgnored private var journalStates: [UUID: JournalState] = [:]
    @ObservationIgnored private var compactionTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeCompactions: [UUID: Task<Void, any Error>] = [:]
    @ObservationIgnored private var localSnapshotDigests: [URL: String] = [:]
    @ObservationIgnored private var publicationWork: Task<Void, Never>?
    @ObservationIgnored private var reclaimWork: Task<Void, Never>?
    @ObservationIgnored private var pendingReclaimIDs: Set<UUID> = []
    @ObservationIgnored private var refreshGeneration = UUID()
    private static let logger = Logger(subsystem: "dev.voxline.workflow", category: "TaskLibrary")
    private static let maxJournalEntries = 256
    private static let maxJournalBytes = 4 * 1_048_576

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
        self.compactionInterval = compactionInterval
        let local = Self.localDocuments(tasksDirectory: tasksDirectory, recentURLs: recentDocumentURLs(),
                                        skipping: [], skippingURLs: [])
        orderedEntryIDs = local.order ?? []
        libraryError = local.error
        entries = sortedEntries(local.entries)
        localSnapshotDigests = local.snapshotDigests
        for recovered in local.pendingJournals {
            journalStates[recovered.taskID] = JournalState(url: recovered.url, journalURL: recovered.journalURL,
                baseDigest: recovered.baseDigest, lastSeq: recovered.lastSeq,
                entryCount: recovered.entryCount, approxBytes: 0)
            scheduleCompaction(for: recovered.taskID, immediate: false)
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
        if let existing = journalStates[task.id], existing.url.standardizedFileURL != fileURL.standardizedFileURL {
            compactionTasks[task.id]?.cancel()
            compactionTasks[task.id] = nil
            journalStates[task.id] = nil
        }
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

    nonisolated static func journalURL(for taskURL: URL, tasksDirectory: URL) -> URL? {
        guard taskURL.deletingLastPathComponent().standardizedFileURL.path == tasksDirectory.standardizedFileURL.path,
              taskURL.pathExtension == "voxline" else { return nil }
        return tasksDirectory.appendingPathComponent(".journals", isDirectory: true)
            .appendingPathComponent(taskURL.deletingPathExtension().lastPathComponent)
            .appendingPathExtension("journal")
    }

    public func save(_ task: ProcessingTask, at url: URL? = nil, publishingImmediately: Bool = true) throws {
        try saveFullSnapshot(task, at: url, publication: publishingImmediately ? .immediate : .deferred)
    }

    private func saveFullSnapshot(_ task: ProcessingTask, at url: URL? = nil, publication: PublicationPolicy) throws {
        let targetURL = url ?? self.url(for: task.id) ?? defaultURL(for: task.id)
        let previous = self.task(for: task.id)
        let previousMedia = previous?.items.map(\.media)
        compactionTasks[task.id]?.cancel()
        compactionTasks[task.id] = nil
        let encoded = try TaskDocumentCodec.encode(task)
        try persist(encoded, task: task, to: targetURL)
        if sharedDocuments?.contains(targetURL) != true {
            localSnapshotDigests[targetURL.standardizedFileURL] = TaskJournal.digest(of: encoded)
            if let journal = Self.journalURL(for: targetURL, tasksDirectory: tasksDirectory),
               FileManager.default.fileExists(atPath: journal.path) {
                try? FileManager.default.removeItem(at: journal)
            }
            journalStates[task.id] = nil
        }
        publishSavedTask(task, at: targetURL, previousMedia: previousMedia, publication: publication)
        reclaimMediaIfNeeded(previous: previous, current: task, previousMedia: previousMedia, excluding: targetURL)
    }

    private func reclaimMediaIfNeeded(previous: ProcessingTask?, current: ProcessingTask,
                                      previousMedia: [MediaIdentity?]?, excluding targetURL: URL) {
        guard let previous, previousMedia != current.items.map(\.media) || previous.items.map(\.id) != current.items.map(\.id) else { return }
        let byID = Dictionary(uniqueKeysWithValues: current.items.map { ($0.id, $0) })
        let removed = Set(previous.items.compactMap { item -> UUID? in
            guard let next = byID[item.id] else { return item.id }
            return item.media != nil && next.media != item.media ? item.id : nil
        })
        guard !removed.isEmpty else { return }
        scheduleReclaimRemovedMedia(removed, excluding: targetURL)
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

    private func publishSavedTask(_ task: ProcessingTask, at targetURL: URL, previousMedia: [MediaIdentity?]?,
                                  publication: PublicationPolicy) {
        register(task, at: targetURL)
        guard let documents = sharedDocuments, documents.contains(targetURL) else { return }
        if previousMedia != task.items.map(\.media) { onMediaSourcesSaved?(task) }
        guard documents.savesCheckpointsLocally else { return }
        scheduleSharedPublication(policy: publication)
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

    private func commitIncremental(taskID: UUID, previous: ProcessingTask, updated: ProcessingTask, publication: PublicationPolicy) throws {
        try updated.validate()
        let targetURL = self.url(for: taskID) ?? defaultURL(for: taskID)
        let previousMedia = previous.items.map(\.media)
        guard let delta = TaskDocumentDelta.diff(from: previous, to: updated) else {
            try saveFullSnapshot(updated, at: targetURL, publication: publication)
            return
        }
        if delta.isEmpty {
            publishSavedTask(updated, at: targetURL, previousMedia: previousMedia, publication: publication)
            return
        }
        if let documents = sharedDocuments, documents.contains(targetURL) {
            guard documents.savesCheckpointsLocally else {
                try saveFullSnapshot(updated, at: targetURL, publication: publication)
                return
            }
            try documents.saveDeltaCheckpoint(from: previous, to: updated, delta: delta, at: targetURL)
            publishSavedTask(updated, at: targetURL, previousMedia: previousMedia, publication: publication)
            reclaimMediaIfNeeded(previous: previous, current: updated, previousMedia: previousMedia, excluding: targetURL)
            return
        }
        guard let journalURL = Self.journalURL(for: targetURL, tasksDirectory: tasksDirectory) else {
            try saveFullSnapshot(updated, at: targetURL, publication: publication)
            return
        }
        let key = targetURL.standardizedFileURL
        let baseDigest: String
        if let existing = journalStates[taskID], existing.url.standardizedFileURL == key {
            _ = try TaskJournal.verifyRegularFile(at: targetURL)
            baseDigest = existing.baseDigest
        } else {
            _ = try TaskJournal.verifyRegularFile(at: targetURL)
            if let cached = localSnapshotDigests[key] {
                baseDigest = cached
            } else {
                let computed = TaskJournal.digest(of: try Data(contentsOf: targetURL))
                localSnapshotDigests[key] = computed
                baseDigest = computed
            }
        }
        let nextSeq = (journalStates[taskID]?.lastSeq ?? 0) + 1
        let line = try TaskJournal.encodeDeltaLine(delta, seq: nextSeq)
        try TaskJournal.appendEncodedDelta(line, baseDigest: baseDigest, to: journalURL)
        recordAppendedDelta(taskID: taskID, targetURL: targetURL, journalURL: journalURL,
                            baseDigest: baseDigest, seq: nextSeq, line: line)
        publishSavedTask(updated, at: targetURL, previousMedia: previousMedia, publication: publication)
        reclaimMediaIfNeeded(previous: previous, current: updated, previousMedia: previousMedia, excluding: targetURL)
    }

    private func recordAppendedDelta(taskID: UUID, targetURL: URL, journalURL: URL,
                                     baseDigest: String, seq: UInt64, line: Data) {
        if var state = journalStates[taskID], state.url.standardizedFileURL == targetURL.standardizedFileURL {
            state.lastSeq = seq
            state.entryCount += 1
            state.approxBytes += line.count
            if state.isCompacting { state.pendingTrailingLines.append((seq, line)) }
            journalStates[taskID] = state
            let exceeds = state.entryCount >= Self.maxJournalEntries || state.approxBytes >= Self.maxJournalBytes
            if !state.isCompacting {
                scheduleCompaction(for: taskID, immediate: exceeds)
            }
        } else {
            journalStates[taskID] = JournalState(url: targetURL, journalURL: journalURL, baseDigest: baseDigest,
                lastSeq: seq, entryCount: 1, approxBytes: line.count)
            scheduleCompaction(for: taskID, immediate: false)
        }
    }

    /// UI edits and cancellation may arrive during encoding. Replay the mutation on the latest
    /// snapshot before committing. Incremental deltas append locally without rewriting the full snapshot.
    func commitWorkerCheckpoint<Result>(taskID: UUID, publishingImmediately: Bool,
                                        mutation: (inout ProcessingTask) throws -> Result) async throws -> Result {
        while let original = task(for: taskID), protectedTaskID == taskID {
            let revision = workerRevision
            var current = original
            let result = try mutation(&current)
            try current.validate()
            let target = url(for: taskID) ?? defaultURL(for: taskID)
            let isShared = sharedDocuments?.contains(target) == true
            let journalURL = isShared ? nil : Self.journalURL(for: target, tasksDirectory: tasksDirectory)
            let delta = publishingImmediately ? nil : TaskDocumentDelta.diff(from: original, to: current)
            if let delta, delta.isEmpty {
                publishSavedTask(current, at: target, previousMedia: original.items.map(\.media),
                                 publication: publishingImmediately ? .immediate : .deferred)
                return result
            }
            if let delta, let documents = sharedDocuments, isShared, documents.savesCheckpointsLocally {
                try documents.saveDeltaCheckpoint(from: original, to: current, delta: delta, at: target)
                publishSavedTask(current, at: target, previousMedia: original.items.map(\.media), publication: .deferred)
                return result
            }
            if let delta, let journalURL {
                let key = target.standardizedFileURL
                let baseDigest: String
                if let existing = journalStates[taskID], existing.url.standardizedFileURL == key {
                    baseDigest = existing.baseDigest
                } else if let cached = localSnapshotDigests[key] {
                    baseDigest = cached
                } else {
                    _ = try TaskJournal.verifyRegularFile(at: target)
                    let computed = TaskJournal.digest(of: try Data(contentsOf: target))
                    localSnapshotDigests[key] = computed
                    baseDigest = computed
                }
                let proposedSeq = (journalStates[taskID]?.lastSeq ?? 0) + 1
                let line = try await Task.detached(priority: .userInitiated) {
                    try TaskJournal.encodeDeltaLine(delta, seq: proposedSeq)
                }.value
                guard revision == workerRevision, protectedTaskID == taskID,
                      (journalStates[taskID]?.lastSeq ?? 0) + 1 == proposedSeq else { continue }
                try TaskJournal.appendEncodedDelta(line, baseDigest: baseDigest, to: journalURL)
                recordAppendedDelta(taskID: taskID, targetURL: target, journalURL: journalURL,
                                    baseDigest: baseDigest, seq: proposedSeq, line: line)
                publishSavedTask(current, at: target, previousMedia: original.items.map(\.media), publication: .deferred)
                return result
            }
            let managed = journalURL != nil
            let (data, staged, stagedDigest) = try await Task.detached(priority: .userInitiated) { [current] in
                let data = try TaskDocumentCodec.encode(current)
                let digest = TaskJournal.digest(of: data)
                guard managed else { return (data, nil as URL?, digest) }
                let directory = target.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let file = directory.appendingPathComponent(".\(UUID()).tmp")
                try data.write(to: file, options: .withoutOverwriting)
                return (data, file, digest)
            }.value
            guard revision == workerRevision, protectedTaskID == taskID else {
                if let staged { try FileManager.default.removeItem(at: staged) }
                continue
            }
            if let staged, let journalURL {
                compactionTasks[taskID]?.cancel()
                compactionTasks[taskID] = nil
                let state = journalStates[taskID]
                let compactedSeq = state?.lastSeq ?? 0
                try TaskJournal.finalizeCompaction(stagedURL: staged, targetDigest: stagedDigest,
                    compactedSeq: compactedSeq, commitSeq: compactedSeq + 1, currentSeq: compactedSeq,
                    targetURL: target, journalURL: journalURL)
                localSnapshotDigests[target.standardizedFileURL] = stagedDigest
                journalStates[taskID] = nil
            } else {
                // External and shared documents retain their scoped/coordinated commit semantics.
                try persist(data, task: current, to: target)
            }
            publishSavedTask(current, at: target, previousMedia: original.items.map(\.media),
                             publication: publishingImmediately ? .immediate : .deferred)
            return result
        }
        throw CheckpointError.taskUnavailable
    }

    private func scheduleCompaction(for taskID: UUID, immediate: Bool) {
        if immediate {
            compactionTasks[taskID]?.cancel()
            compactionTasks[taskID] = nil
        }
        guard compactionTasks[taskID] == nil else { return }
        let delay: Duration = immediate ? .zero : compactionInterval
        compactionTasks[taskID] = Task { [weak self] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) }
                catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.compactionTasks[taskID] = nil
            do { try await self.compactTask(taskID, drain: false) }
            catch { Self.logger.error("Background journal compaction failed: \(error.localizedDescription)") }
        }
    }

    private func compactTask(_ taskID: UUID, drain: Bool) async throws {
        while let running = activeCompactions[taskID] {
            try await running.value
        }
        guard journalStates[taskID] != nil else { return }
        compactionTasks[taskID]?.cancel()
        compactionTasks[taskID] = nil
        let work = Task { @MainActor in
            defer { activeCompactions[taskID] = nil }
            while var state = journalStates[taskID], let current = task(for: taskID),
                  self.url(for: taskID)?.standardizedFileURL == state.url.standardizedFileURL {
                let compactedSeq = state.lastSeq
                let expectedBase = state.baseDigest
                let targetURL = state.url
                let journalURL = state.journalURL
                state.isCompacting = true
                state.pendingTrailingLines = []
                journalStates[taskID] = state
                do {
                    let (stagedURL, targetDigest) = try await Task.detached(priority: .utility) {
                        try TaskJournal.stageSnapshot(current, alongside: targetURL)
                    }.value
                    guard let latestState = journalStates[taskID], latestState.baseDigest == expectedBase,
                          latestState.url.standardizedFileURL == targetURL.standardizedFileURL else {
                        try? FileManager.default.removeItem(at: stagedURL)
                        return
                    }
                    let trailing = latestState.pendingTrailingLines.map(\.line)
                    let commitSeq = latestState.lastSeq + 1
                    try TaskJournal.finalizeCompaction(stagedURL: stagedURL, targetDigest: targetDigest,
                        compactedSeq: compactedSeq, commitSeq: commitSeq, currentSeq: latestState.lastSeq,
                        targetURL: targetURL, journalURL: journalURL, trailingLines: trailing)
                    localSnapshotDigests[targetURL.standardizedFileURL] = targetDigest
                    if latestState.lastSeq == compactedSeq {
                        journalStates[taskID] = nil
                    } else {
                        let bytes = trailing.reduce(0) { $0 + $1.count }
                        journalStates[taskID] = JournalState(url: targetURL, journalURL: journalURL,
                            baseDigest: targetDigest, lastSeq: latestState.lastSeq,
                            entryCount: trailing.count, approxBytes: bytes)
                        if !drain {
                            let exceeds = trailing.count >= Self.maxJournalEntries || bytes >= Self.maxJournalBytes
                            scheduleCompaction(for: taskID, immediate: exceeds)
                            break
                        }
                    }
                } catch {
                    if var failed = journalStates[taskID], failed.baseDigest == expectedBase {
                        failed.isCompacting = false
                        failed.pendingTrailingLines = []
                        journalStates[taskID] = failed
                    }
                    throw error
                }
            }
        }
        activeCompactions[taskID] = work
        try await work.value
    }

    /// Compact pending local delta journals into their canonical `.voxline` snapshots.
    public func flushPendingWrites(taskID: UUID? = nil) async throws {
        let targets = taskID.map { [$0] } ?? Array(journalStates.keys)
        var firstFailure: (any Error)?
        for id in targets {
            compactionTasks[id]?.cancel()
            compactionTasks[id] = nil
            do { try await compactTask(id, drain: true) }
            catch { if firstFailure == nil { firstFailure = error } }
        }
        if let firstFailure { throw firstFailure }
    }

    /// Synchronous best-effort compaction for application termination hooks.
    public func flushPendingWritesSync(taskID: UUID? = nil) {
        let targets = taskID.map { [$0] } ?? Array(journalStates.keys)
        for id in targets {
            compactionTasks[id]?.cancel()
            compactionTasks[id] = nil
            guard let state = journalStates[id], let current = task(for: id) else { continue }
            do {
                let (stagedURL, targetDigest) = try TaskJournal.stageSnapshot(current, alongside: state.url)
                try TaskJournal.finalizeCompaction(stagedURL: stagedURL, targetDigest: targetDigest,
                    compactedSeq: state.lastSeq, commitSeq: state.lastSeq + 1, currentSeq: state.lastSeq,
                    targetURL: state.url, journalURL: state.journalURL)
                localSnapshotDigests[state.url.standardizedFileURL] = targetDigest
                journalStates[id] = nil
            } catch {
                Self.logger.error("Synchronous journal compaction failed: \(error.localizedDescription)")
            }
        }
    }

    /// Compact local delta journals and publish pending shared checkpoints.
    public func flushAndPublish(taskID: UUID? = nil) async throws {
        try await flushPendingWrites(taskID: taskID)
        try await publishSharedCheckpointsAsync()
    }

    private func persist(_ data: Data, task: ProcessingTask? = nil, to url: URL) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        if let sharedDocuments, sharedDocuments.contains(url) {
            if sharedDocuments.savesCheckpointsLocally { try sharedDocuments.saveCheckpoint(data, task: task, to: url) }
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
                if let journal = Self.journalURL(for: logical, tasksDirectory: tasksDirectory) {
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
        compactionTasks[entry.taskID]?.cancel()
        compactionTasks[entry.taskID] = nil
        if let running = activeCompactions[entry.taskID] { _ = try? await running.value }
        journalStates[entry.taskID] = nil
        localSnapshotDigests[url.standardizedFileURL] = nil
        let journal = Self.journalURL(for: url, tasksDirectory: tasksDirectory)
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
        for (url, digest) in local.snapshotDigests where journalStates.values.allSatisfy({ $0.url.standardizedFileURL != url }) {
            localSnapshotDigests[url] = digest
        }
        for recovered in local.pendingJournals where journalStates[recovered.taskID] == nil {
            journalStates[recovered.taskID] = JournalState(url: recovered.url, journalURL: recovered.journalURL,
                baseDigest: recovered.baseDigest, lastSeq: recovered.lastSeq,
                entryCount: recovered.entryCount, approxBytes: 0)
            scheduleCompaction(for: recovered.taskID, immediate: false)
        }
        if orderedEntryIDs == previousOrder, let order = local.order { orderedEntryIDs = order }
        if let error = local.error { libraryError = error }
        entries = sortedEntries(found)
    }

    private struct PendingJournal: Sendable {
        let taskID: UUID
        let url: URL
        let journalURL: URL
        let baseDigest: String
        let lastSeq: UInt64
        let entryCount: Int
    }

    private struct LocalDocuments: Sendable {
        var entries: [Entry] = []
        var order: [String]?
        var error: String?
        var snapshotDigests: [URL: String] = [:]
        var pendingJournals: [PendingJournal] = []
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
                var task: ProcessingTask
                if let journal = Self.journalURL(for: url, tasksDirectory: tasksDirectory) {
                    let recovered = try TaskJournal.recover(snapshotURL: url, journalURL: journal)
                    task = recovered.task
                    result.snapshotDigests[url.standardizedFileURL] = recovered.snapshotDigest
                    if recovered.hasPendingEntries {
                        result.pendingJournals.append(PendingJournal(taskID: task.id, url: url, journalURL: journal,
                            baseDigest: recovered.snapshotDigest, lastSeq: recovered.lastSequence, entryCount: recovered.entryCount))
                    }
                } else {
                    task = try TaskDocumentCodec.decode(Data(contentsOf: url))
                }
                task.interruptRunningItems()
                guard seenIDs.insert(task.id).inserted else { continue }
                result.entries.append(Entry(id: task.id.uuidString, taskID: task.id, url: url, task: task, failure: nil))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile && !localURLs.contains(url) {
                continue // Deleted documents can remain in the system recent list.
            } catch {
                result.entries.append(Entry(id: url.absoluteString, taskID: UUID(), url: url, task: nil, failure: .init(error)))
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
