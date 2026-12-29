import Foundation
import VoxlineCore
import VoxlineMedia

public struct StorageTaskReference: Identifiable, Hashable, Sendable {
    public var id: String { "\(taskID.uuidString):\(mediaID.uuidString)" }
    public let taskID: UUID
    public let taskTitle: String
    public let mediaID: UUID
    public let itemTitle: String

    public init(taskID: UUID, taskTitle: String, mediaID: UUID, itemTitle: String) {
        self.taskID = taskID
        self.taskTitle = taskTitle
        self.mediaID = mediaID
        self.itemTitle = itemTitle
    }
}

public enum StorageProtectionReason: Equatable, Sendable {
    case inUse
    case queuedOrRunning
    case syncUploading
    case incompleteTranscription
    case incompleteScan
}

public struct ManagedMediaStorageEntry: Identifiable, Equatable, Sendable {
    public var id: URL { containerURL }
    public let containerURL: URL
    public let fileName: String
    public let byteCount: Int64
    public let modifiedAt: Date?
    public let references: [StorageTaskReference]
    public let associationRecordURLs: [URL]
    let fingerprints: Set<String>
    public let protectionReason: StorageProtectionReason?
    public let isUnused: Bool

    public var isRemovable: Bool { protectionReason == nil }
    public var referencedTaskIDs: Set<UUID> { Set(references.map(\.taskID)) }
    public var referencedMediaIDs: Set<UUID> { Set(references.map(\.mediaID)) }
}

public enum ProcessingCacheKind: String, CaseIterable, Sendable, Hashable {
    case audioExtraction
    case transcription
}

public struct ProcessingCacheEntry: Identifiable, Equatable, Sendable {
    public struct ID: Hashable, Sendable {
        public let kind: ProcessingCacheKind
        public let mediaID: UUID
        public init(kind: ProcessingCacheKind, mediaID: UUID) {
            self.kind = kind
            self.mediaID = mediaID
        }
    }

    public let id: ID
    public var kind: ProcessingCacheKind { id.kind }
    public var mediaID: UUID { id.mediaID }
    public let directoryURL: URL
    public let byteCount: Int64
    public let modifiedAt: Date?
    public let references: [StorageTaskReference]
    public let protectionReason: StorageProtectionReason?
    public let isUnused: Bool

    public var isRemovable: Bool { protectionReason == nil }
}

public struct OrphanedAssociationEntry: Identifiable, Equatable, Sendable {
    public var id: URL { recordURL }
    public let recordURL: URL
    public let mediaID: UUID
    public let fileName: String
    public let byteCount: Int64
    public let isMissingFile: Bool
}

public struct LocalStorageInventory: Sendable {
    public let managedMedia: [ManagedMediaStorageEntry]
    public let processingCaches: [ProcessingCacheEntry]
    public let orphanedAssociations: [OrphanedAssociationEntry]

    public let managedMediaBytes: Int64
    public let processingCacheBytes: Int64
    public let modelBytes: Int64
    public let taskDocumentsBytes: Int64
    public let availableDiskBytes: Int64?

    public let hasUndownloadedCloudTask: Bool
    public let warnings: [String]
    public let isReferenceGraphComplete: Bool
    public let isTotalComplete: Bool

    public var totalMeasuredBytes: Int64 {
        managedMediaBytes + processingCacheBytes + modelBytes + taskDocumentsBytes
    }

    public let unusedManagedMedia: [ManagedMediaStorageEntry]
    public let unusedCaches: [ProcessingCacheEntry]
    public let unusedBytes: Int64

    public func relatedCaches(removing containers: Set<URL>) -> [ProcessingCacheEntry] {
        var affected = Set<UUID>(), retained = Set<UUID>()
        for entry in managedMedia {
            if containers.contains(entry.id) { affected.formUnion(entry.referencedMediaIDs) }
            else { retained.formUnion(entry.referencedMediaIDs) }
        }
        affected.subtract(retained)
        return processingCaches.filter { $0.isRemovable && affected.contains($0.mediaID) }
    }

    public var hasUnusedItems: Bool {
        !unusedManagedMedia.isEmpty || !unusedCaches.isEmpty || !orphanedAssociations.isEmpty
    }
}

public struct StorageCleanupOutcome: Sendable, Equatable {
    public fileprivate(set) var removedCount = 0
    public fileprivate(set) var reclaimedBytes: Int64 = 0
    public fileprivate(set) var skippedReasons: [String] = []
    public fileprivate(set) var fileFailures: [String] = []
    public fileprivate(set) var associationFailures: [String] = []

    public var failures: [String] { fileFailures + associationFailures }
    public var hasFailures: Bool { !fileFailures.isEmpty || !associationFailures.isEmpty }
    public var hasSkips: Bool { !skippedReasons.isEmpty }
}

/// Scans and cleans device-local storage under app-owned roots without touching task documents,
/// cloud originals, external files, or exported deliverables.
@MainActor
public final class LocalStorageManager {
    private let library: TaskLibrary
    private let queue: TaskProcessingQueue?
    private let syncCoordinator: TaskSyncCoordinator?
    private let applicationSupport: URL
    private let caches: URL
    let managedMedia: ManagedMediaStore
    private let audioExtractor: AudioExtractor

    public init(library: TaskLibrary,
                queue: TaskProcessingQueue? = nil,
                syncCoordinator: TaskSyncCoordinator? = nil,
                applicationSupport: URL = .applicationSupportDirectory,
                caches: URL = .cachesDirectory,
                managedMedia: ManagedMediaStore? = nil,
                audioExtractor: AudioExtractor = .shared) {
        self.library = library
        self.queue = queue
        self.syncCoordinator = syncCoordinator
        self.applicationSupport = applicationSupport
        self.caches = caches
        if let managedMedia {
            self.managedMedia = managedMedia
        } else if applicationSupport.standardizedFileURL == URL.applicationSupportDirectory.standardizedFileURL {
            self.managedMedia = .shared
        } else {
            self.managedMedia = ManagedMediaStore(applicationSupport: applicationSupport)
        }
        self.audioExtractor = audioExtractor
    }

    private struct RuntimeSnapshot: Sendable {
        let taskContext: TaskLibrary.StorageTaskContext
        let scheduledMediaIDs: Set<UUID>
        let uploadingFingerprints: Set<String>
        let isSyncChanging: Bool
        let activeLeases: Set<URL>
        let entryDownloadRequired: Bool
        let entryUnreadableWarnings: [String]
    }

    private func captureRuntimeSnapshot() -> RuntimeSnapshot {
        let context = library.storageScanContext()
        let entryDownloadRequired = library.entries.contains { $0.failure == .downloadRequired }
        let entryUnreadable = library.entries.compactMap { entry -> String? in
            guard case .unreadable(let msg) = entry.failure else { return nil }
            return "\(entry.title)：\(msg)"
        }
        return RuntimeSnapshot(
            taskContext: context,
            scheduledMediaIDs: queue?.scheduledMediaIDs ?? [],
            uploadingFingerprints: syncCoordinator?.uploadingOriginalFingerprints ?? [],
            isSyncChanging: syncCoordinator?.isChanging ?? false,
            activeLeases: managedMedia.activeContainers(),
            entryDownloadRequired: entryDownloadRequired,
            entryUnreadableWarnings: entryUnreadable
        )
    }

    public func scan() async throws -> LocalStorageInventory {
        try await inventory(for: nil)
    }

    private func inventory(for selection: Selection?) async throws -> LocalStorageInventory {
        let snapshot = captureRuntimeSnapshot()
        let appSupport = applicationSupport
        let cachesDir = caches
        let managed = managedMedia
        let worker = Task.detached(priority: .utility) {
            try Self.buildInventory(snapshot: snapshot, applicationSupport: appSupport, caches: cachesDir,
                                    managedMedia: managed, selection: selection)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    private func currentCacheProtection(for entry: ProcessingCacheEntry) -> StorageProtectionReason? {
        if let existing = entry.protectionReason { return existing }
        if let queue, queue.scheduledMediaIDs.contains(entry.mediaID) { return .queuedOrRunning }
        if let protectedID = library.protectedTaskID, entry.references.contains(where: { $0.taskID == protectedID }) {
            return .queuedOrRunning
        }
        return nil
    }

    private func currentManagedMediaProtection(for entry: ManagedMediaStorageEntry) -> StorageProtectionReason? {
        if let existing = entry.protectionReason { return existing }
        if managedMedia.isContainerActive(entry.containerURL) { return .inUse }
        if let protectedID = library.protectedTaskID, entry.references.contains(where: { $0.taskID == protectedID }) {
            return .queuedOrRunning
        }
        if let queue, entry.references.contains(where: { queue.scheduledMediaIDs.contains($0.mediaID) }) {
            return .queuedOrRunning
        }
        if let syncCoordinator, syncCoordinator.isChanging || !entry.fingerprints.isDisjoint(with: syncCoordinator.uploadingOriginalFingerprints) { return .syncUploading }
        return nil
    }

    private func deleteCacheEntry(_ entry: ProcessingCacheEntry) async -> (removed: Bool, skippedReason: String?, failure: String?) {
        if let reason = currentCacheProtection(for: entry) {
            return (false, Self.skipMessage(name: entry.mediaID.uuidString, reason: reason), nil)
        }
        if entry.kind == .audioExtraction {
            do {
                switch try await audioExtractor.removeCache(for: entry.mediaID, cachesDirectory: caches) {
                case .removed: return (true, nil, nil)
                case .absent: return (false, nil, nil)
                case .busy: return (false, Self.skipMessage(name: entry.mediaID.uuidString, reason: .queuedOrRunning), nil)
                case .skippedSymlink: return (false, nil, String(localized: "已跳过符号链接目录。", bundle: voxlineLocalizationBundle))
                }
            } catch {
                return (false, nil, "\(entry.mediaID.uuidString)：\(error.localizedDescription)")
            }
        }
        let transcriptionRoot = caches.appendingPathComponent(TranscriptionEvidenceCodec.directoryPath, isDirectory: true).standardizedFileURL
        let outcome = await Task.detached(priority: .utility) {
            Self.removeCacheDirectory(entry.directoryURL, inside: transcriptionRoot)
        }.value
        return (outcome.removed, nil, outcome.failure)
    }

    // A cleanup scan rechecks references across the library but measures only its targets.
    private struct Selection: Sendable {
        var media: [URL: Set<UUID>] = [:]
        var caches: Set<ProcessingCacheEntry.ID> = []
        var associations: Set<URL> = []
        var includeRelatedCaches = false
        var unusedOnly = false
    }

    public func clearProcessingCaches(selectedIDs: Set<ProcessingCacheEntry.ID>) async throws -> StorageCleanupOutcome {
        try await clean(.init(caches: selectedIDs))
    }

    public func removeManagedMedia(expectedTaskIDsByContainer: [URL: Set<UUID>],
                                   alsoClearCaches: Bool = false) async throws -> StorageCleanupOutcome {
        try await clean(.init(media: expectedTaskIDsByContainer, includeRelatedCaches: alsoClearCaches))
    }

    public func cleanUnusedFiles(managedContainers: Set<URL>, caches: Set<ProcessingCacheEntry.ID>,
                                 associations: Set<URL>) async throws -> StorageCleanupOutcome {
        let media = Dictionary(uniqueKeysWithValues: managedContainers.map { ($0, Set<UUID>()) })
        return try await clean(.init(media: media, caches: caches, associations: associations, unusedOnly: true))
    }

    private func clean(_ selection: Selection) async throws -> StorageCleanupOutcome {
        var result = StorageCleanupOutcome()
        guard !selection.media.isEmpty || !selection.caches.isEmpty || !selection.associations.isEmpty else { return result }
        let fresh = try await inventory(for: selection)
        try Task.checkCancellation()
        if selection.unusedOnly && !fresh.isReferenceGraphComplete {
            result.skippedReasons.append(String(localized: "任务或媒体关联扫描不完整，已取消未使用文件清理。", bundle: voxlineLocalizationBundle))
            return result
        }

        let byContainer = Dictionary(uniqueKeysWithValues: fresh.managedMedia.map { ($0.id, $0) })
        var removedContainers = Set<URL>(), removedMediaIDs = Set<UUID>()
        for (url, confirmed) in selection.media {
            guard let entry = byContainer[url.standardizedFileURL], !selection.unusedOnly || entry.isUnused else {
                result.skippedReasons.append(String(localized: "“\(url.lastPathComponent)”状态已变化，已跳过。", bundle: voxlineLocalizationBundle))
                continue
            }
            if let reason = currentManagedMediaProtection(for: entry) {
                result.skippedReasons.append(Self.skipMessage(name: entry.fileName, reason: reason))
                continue
            }
            guard entry.referencedTaskIDs.isSubset(of: confirmed) else {
                result.skippedReasons.append(String(localized: "“\(entry.fileName)”新增了任务引用，已跳过，请重新扫描后确认。", bundle: voxlineLocalizationBundle))
                continue
            }
            let removal = await Task.detached(priority: .utility) { [applicationSupport, managedMedia] in
                LocalMediaStore.removeManagedContainer(entry.containerURL, associationRecords: entry.associationRecordURLs,
                                                       applicationSupport: applicationSupport, managedMedia: managedMedia)
            }.value
            if removal.removedContainer {
                result.removedCount += 1
                result.reclaimedBytes += entry.byteCount
                removedContainers.insert(entry.id)
                removedMediaIDs.formUnion(entry.referencedMediaIDs)
            }
            if let failure = removal.fileFailure { result.fileFailures.append(failure) }
            result.associationFailures.append(contentsOf: removal.associationFailures)
        }
        if !removedMediaIDs.isEmpty {
            NotificationCenter.default.post(name: .localMediaAssociationsDidChange, object: nil,
                                            userInfo: ["removedMediaIDs": removedMediaIDs])
        }

        var cacheIDs = selection.caches
        if selection.includeRelatedCaches {
            cacheIDs.formUnion(fresh.relatedCaches(removing: removedContainers).map(\.id))
        }
        for entry in fresh.processingCaches where cacheIDs.contains(entry.id) {
            guard !selection.unusedOnly || entry.isUnused else {
                result.skippedReasons.append(String(localized: "缓存项状态已变化，已跳过。", bundle: voxlineLocalizationBundle))
                continue
            }
            let outcome = await deleteCacheEntry(entry)
            if outcome.removed {
                result.removedCount += 1
                result.reclaimedBytes += entry.byteCount
            }
            if let skip = outcome.skippedReason { result.skippedReasons.append(skip) }
            if let failure = outcome.failure { result.fileFailures.append(failure) }
        }

        // Orphaned records exclude bookmarks removed with their managed containers.
        let records = fresh.orphanedAssociations.filter { selection.associations.contains($0.id) }
        if !records.isEmpty {
            let outcome = await Task.detached(priority: .utility) { [applicationSupport] in
                LocalMediaStore.removeOrphanedAssociations(records.map(\.recordURL), applicationSupport: applicationSupport)
            }.value
            result.removedCount += outcome.removed.count
            for item in records where outcome.removed.contains(item.id) { result.reclaimedBytes += item.byteCount }
            result.associationFailures.append(contentsOf: outcome.failures)
        }
        return result
    }

    // MARK: - Read-Only Inventory Builder

    nonisolated private static func buildInventory(snapshot: RuntimeSnapshot,
                                                   applicationSupport: URL,
                                                   caches: URL,
                                                   managedMedia: ManagedMediaStore, selection: Selection?) throws -> LocalStorageInventory {
        try Task.checkCancellation()
        var warnings: [String] = []

        // 1. Complete task reference scan across local, shared, open, and recent documents.
        // Merge every readable copy of a task instead of overwriting by task ID so media referenced
        // only by another local/shared/recent version is never misclassified as unused.
        var allTasks: [ProcessingTask] = snapshot.taskContext.inMemoryTasks
        var hasUndownloadedCloudTask = snapshot.entryDownloadRequired
        do {
            let scan = try TaskLibrary.scanTasks(
                excluding: nil,
                tasksDirectory: snapshot.taskContext.tasksDirectory,
                sharedDirectory: snapshot.taskContext.sharedDirectory,
                knownURLs: snapshot.taskContext.knownURLs
            )
            hasUndownloadedCloudTask = hasUndownloadedCloudTask || scan.hasUndownloadedCloudTask
            warnings.append(contentsOf: scan.warnings)
            allTasks.append(contentsOf: scan.tasks)
        } catch is CancellationError { throw CancellationError() }
        catch {
            warnings.append(error.localizedDescription)
        }
        for warning in snapshot.entryUnreadableWarnings where !warnings.contains(warning) {
            warnings.append(warning)
        }

        var itemsByMediaID: [UUID: [(task: ProcessingTask, item: TaskMediaItem)]] = [:]
        for task in allTasks {
            for item in task.items {
                itemsByMediaID[item.id, default: []].append((task, item))
            }
        }

        try Task.checkCancellation()

        // 2. Device-local association records (never triggers cloud fallback).
        let taskScanComplete = !hasUndownloadedCloudTask && warnings.isEmpty
        let associationSnapshot = try LocalMediaStore.inspectAssociations(applicationSupport: applicationSupport, managedMedia: managedMedia)
        warnings.append(contentsOf: associationSnapshot.warnings)
        let isReferenceGraphComplete = taskScanComplete && associationSnapshot.warnings.isEmpty

        var associationsByContainer: [URL: [LocalAssociationRecord]] = [:]
        for record in associationSnapshot.records {
            if let container = record.managedContainer {
                associationsByContainer[container.standardizedFileURL, default: []].append(record)
            }
        }

        // 3. Managed media containers under ImportedMedia/<UUID>/
        var managedEntries: [ManagedMediaStorageEntry] = []
        var totalManagedBytes: Int64 = 0
        var seenManagedFileIDs = Set<AnyHashable>()
        var categoryScanFailed = false

        let managedRoot = managedMedia.rootURL
        let managedSubdirs: [URL]
        do {
            managedSubdirs = try FileManager.default.contentsOfDirectory(
                at: managedRoot,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            managedSubdirs = []
        } catch {
            managedSubdirs = []
            categoryScanFailed = true
            warnings.append("\(managedRoot.path)：\(error.localizedDescription)")
        }

        for dir in managedSubdirs {
            try Task.checkCancellation()
            let values = try? dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
            guard values?.isSymbolicLink != true, values?.isDirectory == true,
                  UUID(uuidString: dir.lastPathComponent) != nil else { continue }
            let key = dir.standardizedFileURL
            let measure = selection.map { $0.media[key] != nil } ?? true
            let measurement = measure ? try measureDirectory(dir, globalSeenIDs: &seenManagedFileIDs) : DirectoryMeasurement()
            if let error = measurement.warning {
                categoryScanFailed = true
                warnings.append(error)
            }
            totalManagedBytes += measurement.uniqueAddedBytes

            let records = associationsByContainer[key] ?? []
            var refs: [StorageTaskReference] = []
            var seenRefIDs = Set<String>()
            var matchedPairs: [(task: ProcessingTask, item: TaskMediaItem)] = []
            var fingerprints = Set<String>()

            for record in records {
                fingerprints.insert(record.identity.fingerprint)
                for pair in itemsByMediaID[record.mediaID] ?? [] {
                    guard let media = pair.item.media, media.matchesContent(of: record.identity) else { continue }
                    let ref = StorageTaskReference(taskID: pair.task.id, taskTitle: pair.task.title,
                                                   mediaID: pair.item.id, itemTitle: pair.item.title)
                    if seenRefIDs.insert(ref.id).inserted {
                        refs.append(ref)
                        matchedPairs.append(pair)
                    }
                }
            }

            let isActiveLease = snapshot.activeLeases.contains(key)
            let isQueuedOrRunning = matchedPairs.contains { pair in
                snapshot.taskContext.protectedTaskID == pair.task.id
                    || snapshot.scheduledMediaIDs.contains(pair.item.id)
            }
            let isSyncUploading = snapshot.isSyncChanging || !fingerprints.isDisjoint(with: snapshot.uploadingFingerprints)
            let needsOriginalForTranscription = matchedPairs.contains { pair in
                !pair.item.hasSourceSubtitles && pair.item.status != .completed && pair.item.media != nil
            }

            let protection: StorageProtectionReason?
            if isActiveLease {
                protection = .inUse
            } else if isQueuedOrRunning {
                protection = .queuedOrRunning
            } else if isSyncUploading {
                protection = .syncUploading
            } else if needsOriginalForTranscription {
                protection = .incompleteTranscription
            } else if !isReferenceGraphComplete {
                protection = .incompleteScan
            } else {
                protection = nil
            }

            let isUnused = isReferenceGraphComplete && refs.isEmpty && protection == nil
            let displayName = measurement.primaryFileName ?? records.first?.identity.fileName ?? dir.lastPathComponent
            managedEntries.append(ManagedMediaStorageEntry(
                containerURL: key,
                fileName: displayName,
                byteCount: measurement.directoryBytes,
                modifiedAt: values?.contentModificationDate,
                references: refs.sorted { $0.taskTitle.localizedStandardCompare($1.taskTitle) == .orderedAscending },
                associationRecordURLs: records.map(\.recordURL),
                fingerprints: fingerprints,
                protectionReason: protection,
                isUnused: isUnused
            ))
        }
        managedEntries.sort {
            if $0.byteCount != $1.byteCount { return $0.byteCount > $1.byteCount }
            return $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending
        }

        // 4. Processing caches (audio extraction + transcription diagnostics/evidence).
        var cacheEntries: [ProcessingCacheEntry] = []
        var totalCacheBytes: Int64 = 0
        var seenCacheFileIDs = Set<AnyHashable>()

        let relatedIDs = selection?.includeRelatedCaches == true
            ? Set(managedEntries.filter { selection?.media[$0.id] != nil }.flatMap(\.referencedMediaIDs)) : []
        let cacheSpecs: [(ProcessingCacheKind, URL)] = [
            (.audioExtraction, caches.appendingPathComponent(AudioExtractor.directoryPath, isDirectory: true)),
            (.transcription, caches.appendingPathComponent(TranscriptionEvidenceCodec.directoryPath, isDirectory: true))
        ]
        for (kind, root) in cacheSpecs {
            try Task.checkCancellation()
            let subdirs: [URL]
            do {
                subdirs = try FileManager.default.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                )
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                subdirs = []
            } catch {
                subdirs = []
                categoryScanFailed = true
                warnings.append("\(root.path)：\(error.localizedDescription)")
            }

            for dir in subdirs {
                try Task.checkCancellation()
                let values = try? dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
                guard values?.isSymbolicLink != true, values?.isDirectory == true,
                      let mediaID = UUID(uuidString: dir.lastPathComponent) else { continue }
                let cacheID = ProcessingCacheEntry.ID(kind: kind, mediaID: mediaID)
                if let selection, !selection.caches.contains(cacheID), !relatedIDs.contains(mediaID) { continue }
                let measurement = try measureDirectory(dir, globalSeenIDs: &seenCacheFileIDs)
                if let error = measurement.warning {
                    categoryScanFailed = true
                    warnings.append(error)
                }
                totalCacheBytes += measurement.uniqueAddedBytes

                let pairs = itemsByMediaID[mediaID] ?? []
                var seenCacheRefs = Set<String>()
                var refs: [StorageTaskReference] = []
                for pair in pairs {
                    let ref = StorageTaskReference(taskID: pair.task.id, taskTitle: pair.task.title,
                                                   mediaID: pair.item.id, itemTitle: pair.item.title)
                    if seenCacheRefs.insert(ref.id).inserted { refs.append(ref) }
                }
                let isQueuedOrRunning = snapshot.scheduledMediaIDs.contains(mediaID)
                    || pairs.contains { snapshot.taskContext.protectedTaskID == $0.task.id }
                let protection: StorageProtectionReason?
                if isQueuedOrRunning {
                    protection = .queuedOrRunning
                } else if refs.isEmpty && !taskScanComplete {
                    protection = .incompleteScan
                } else {
                    protection = nil
                }

                let isUnused = isReferenceGraphComplete && refs.isEmpty && protection == nil
                cacheEntries.append(ProcessingCacheEntry(
                    id: cacheID,
                    directoryURL: dir.standardizedFileURL,
                    byteCount: measurement.directoryBytes,
                    modifiedAt: values?.contentModificationDate,
                    references: refs.sorted { $0.taskTitle.localizedStandardCompare($1.taskTitle) == .orderedAscending },
                    protectionReason: protection,
                    isUnused: isUnused
                ))
            }
        }
        cacheEntries.sort { $0.byteCount > $1.byteCount }

        // 5. Orphaned / stale associations (only when reference graph is complete).
        var orphanedAssociations: [OrphanedAssociationEntry] = []
        let unusedMedia = managedEntries.filter(\.isUnused)
        let unusedCaches = cacheEntries.filter(\.isUnused)
        if isReferenceGraphComplete && selection?.associations.isEmpty != true {
            let unusedManagedAssociationURLs = Set(
                unusedMedia.flatMap(\.associationRecordURLs).map(\.standardizedFileURL)
            )
            for record in associationSnapshot.records {
                let recordURL = record.recordURL.standardizedFileURL
                if let selection, !selection.associations.contains(recordURL) { continue }
                guard !unusedManagedAssociationURLs.contains(recordURL) else { continue }
                if let container = record.managedContainer, snapshot.activeLeases.contains(container.standardizedFileURL) {
                    continue
                }
                let isReferenced = (itemsByMediaID[record.mediaID] ?? []).contains { pair in
                    pair.item.media?.matchesContent(of: record.identity) == true
                }
                if record.isMissingFile || !isReferenced {
                    let bytes = fileAllocatedBytes(recordURL)
                    orphanedAssociations.append(OrphanedAssociationEntry(
                        recordURL: recordURL,
                        mediaID: record.mediaID,
                        fileName: record.identity.fileName,
                        byteCount: bytes,
                        isMissingFile: record.isMissingFile
                    ))
                }
            }
        }

        // 6. Read-only category totals: Whisper models & local task documents.
        var modelBytes: Int64 = 0, taskBytes: Int64 = 0
        if selection == nil {
            var seen = Set<AnyHashable>()
            let models = try measureDirectory(applicationSupport.appendingPathComponent("Voxline/Models"), globalSeenIDs: &seen)
            let tasks = try measureDirectory(snapshot.taskContext.tasksDirectory, globalSeenIDs: &seen)
            modelBytes = models.uniqueAddedBytes
            taskBytes = tasks.uniqueAddedBytes
            for error in [models.warning, tasks.warning].compactMap({ $0 }) {
                warnings.append(error)
                categoryScanFailed = true
            }
        }
        let unusedBytes = unusedMedia.reduce(Int64(0)) { $0 + $1.byteCount }
            + unusedCaches.reduce(Int64(0)) { $0 + $1.byteCount }
            + orphanedAssociations.reduce(Int64(0)) { $0 + $1.byteCount }

        return LocalStorageInventory(
            managedMedia: managedEntries,
            processingCaches: cacheEntries,
            orphanedAssociations: orphanedAssociations,
            managedMediaBytes: totalManagedBytes,
            processingCacheBytes: totalCacheBytes,
            modelBytes: modelBytes,
            taskDocumentsBytes: taskBytes,
            availableDiskBytes: selection == nil ? availableCapacity(for: applicationSupport) : nil,
            hasUndownloadedCloudTask: hasUndownloadedCloudTask,
            warnings: warnings,
            isReferenceGraphComplete: isReferenceGraphComplete,
            isTotalComplete: selection == nil && isReferenceGraphComplete && !categoryScanFailed,
            unusedManagedMedia: unusedMedia, unusedCaches: unusedCaches, unusedBytes: unusedBytes
        )
    }

    // MARK: - File Measurement & Safe Cache Deletion

    private struct DirectoryMeasurement {
        var directoryBytes: Int64 = 0
        var uniqueAddedBytes: Int64 = 0
        var primaryFileName: String?
        var warning: String?
    }

    nonisolated private static func measureDirectory(_ root: URL,
                                                     globalSeenIDs: inout Set<AnyHashable>) throws -> DirectoryMeasurement {
        var result = DirectoryMeasurement()
        guard FileManager.default.fileExists(atPath: root.path) else { return result }
        if try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true { return result }
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey,
            .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey, .fileResourceIdentifierKey
        ]
        var localSeenIDs = Set<AnyHashable>()
        var enumerationWarning: String?
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { url, error in
                if enumerationWarning == nil { enumerationWarning = "\(url.lastPathComponent)：\(error.localizedDescription)" }
                return true
            }
        ) else {
            result.warning = "\(root.lastPathComponent)：\(CocoaError(.fileReadUnknown).localizedDescription)"
            return result
        }

        let resourceKeys = Set(keys)
        for case let item as URL in enumerator {
            try Task.checkCancellation()
            let values: URLResourceValues
            do { values = try item.resourceValues(forKeys: resourceKeys) }
            catch {
                enumerationWarning = error.localizedDescription
                continue
            }
            if values.isSymbolicLink == true {
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            guard values.isRegularFile == true else { continue }
            if result.primaryFileName == nil { result.primaryFileName = item.lastPathComponent }
            let size = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0)
            let fileID: AnyHashable = (values.fileResourceIdentifier as? AnyHashable) ?? AnyHashable(item.standardizedFileURL)
            if localSeenIDs.insert(fileID).inserted {
                result.directoryBytes += size
            }
            if globalSeenIDs.insert(fileID).inserted {
                result.uniqueAddedBytes += size
            }
        }
        result.warning = enumerationWarning
        return result
    }

    nonisolated private static func fileAllocatedBytes(_ url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0)
    }

    nonisolated private static func availableCapacity(for url: URL) -> Int64? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        if let important = values.volumeAvailableCapacityForImportantUsage { return important }
        if let standard = values.volumeAvailableCapacity { return Int64(standard) }
        return nil
    }

    nonisolated private static func removeCacheDirectory(_ target: URL, inside expectedRoot: URL) -> (removed: Bool, failure: String?) {
        let standardized = target.standardizedFileURL
        guard UUID(uuidString: standardized.lastPathComponent) != nil,
              standardized.deletingLastPathComponent().path == expectedRoot.standardizedFileURL.path else {
            return (false, String(localized: "目标路径不在受管缓存目录内。", bundle: voxlineLocalizationBundle))
        }
        if let values = try? standardized.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
            return (false, String(localized: "已跳过符号链接目录。", bundle: voxlineLocalizationBundle))
        }
        do {
            try FileManager.default.removeItem(at: standardized)
            return (true, nil)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return (false, nil)
        } catch {
            return (false, "\(standardized.lastPathComponent)：\(error.localizedDescription)")
        }
    }

    nonisolated private static func skipMessage(name: String, reason: StorageProtectionReason) -> String {
        switch reason {
        case .inUse: String(localized: "“\(name)”正在使用中，已跳过。", bundle: voxlineLocalizationBundle)
        case .queuedOrRunning: String(localized: "“\(name)”所属任务正在队列中处理，已跳过。", bundle: voxlineLocalizationBundle)
        case .syncUploading: String(localized: "“\(name)”正在上传至 iCloud，已跳过。", bundle: voxlineLocalizationBundle)
        case .incompleteTranscription: String(localized: "“\(name)”仍有未完成转写的任务依赖原件，已跳过。", bundle: voxlineLocalizationBundle)
        case .incompleteScan: String(localized: "任务或媒体关联扫描不完整，已跳过“\(name)”。", bundle: voxlineLocalizationBundle)
        }
    }
}
