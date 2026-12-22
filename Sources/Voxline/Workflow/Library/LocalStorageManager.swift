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
    case pendingRecoveryEvidence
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

    public var unusedManagedMedia: [ManagedMediaStorageEntry] { managedMedia.filter(\.isUnused) }
    public var unusedCaches: [ProcessingCacheEntry] { processingCaches.filter(\.isUnused) }

    public var unusedBytes: Int64 {
        unusedManagedMedia.reduce(0) { $0 + $1.byteCount }
            + unusedCaches.reduce(0) { $0 + $1.byteCount }
            + orphanedAssociations.reduce(0) { $0 + $1.byteCount }
    }

    public var hasUnusedItems: Bool {
        !unusedManagedMedia.isEmpty || !unusedCaches.isEmpty || !orphanedAssociations.isEmpty
    }
}

public struct StorageCleanupOutcome: Sendable, Equatable {
    public let removedCount: Int
    public let reclaimedBytes: Int64
    public let skippedReasons: [String]
    public let fileFailures: [String]
    public let associationFailures: [String]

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
        let queueTaskID: UUID?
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
            queueTaskID: queue?.taskID,
            uploadingFingerprints: syncCoordinator?.uploadingOriginalFingerprints ?? [],
            isSyncChanging: syncCoordinator?.isChanging ?? false,
            activeLeases: managedMedia.activeContainers(),
            entryDownloadRequired: entryDownloadRequired,
            entryUnreadableWarnings: entryUnreadable
        )
    }

    public func scan() async throws -> LocalStorageInventory {
        let snapshot = captureRuntimeSnapshot()
        let appSupport = applicationSupport
        let cachesDir = caches
        let managed = managedMedia
        return try await Task.detached(priority: .utility) {
            try Self.buildInventory(snapshot: snapshot, applicationSupport: appSupport, caches: cachesDir, managedMedia: managed)
        }.value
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
        if let syncCoordinator, syncCoordinator.isChanging || syncCoordinator.isCopyingOriginalMedia { return .syncUploading }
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

    // MARK: - Action 1: Clear Processing Caches

    public func clearProcessingCaches(selectedIDs: Set<ProcessingCacheEntry.ID>) async throws -> StorageCleanupOutcome {
        guard !selectedIDs.isEmpty else {
            return StorageCleanupOutcome(removedCount: 0, reclaimedBytes: 0, skippedReasons: [], fileFailures: [], associationFailures: [])
        }
        let fresh = try await scan()
        let byID = Dictionary(uniqueKeysWithValues: fresh.processingCaches.map { ($0.id, $0) })

        var removed = 0
        var reclaimed: Int64 = 0
        var skips: [String] = []
        var failures: [String] = []

        for id in selectedIDs {
            guard let entry = byID[id] else { continue }
            let outcome = await deleteCacheEntry(entry)
            if outcome.removed {
                removed += 1
                reclaimed += entry.byteCount
            }
            if let skip = outcome.skippedReason { skips.append(skip) }
            if let error = outcome.failure { failures.append(error) }
        }
        return StorageCleanupOutcome(removedCount: removed, reclaimedBytes: reclaimed,
                                     skippedReasons: skips, fileFailures: failures, associationFailures: [])
    }

    // MARK: - Action 2: Remove Selected Managed Media

    /// `expectedTaskIDsByContainer` records the set of affected tasks confirmed by the user.
    /// If new task references appeared since the inventory was scanned, the container is skipped safely.
    public func removeManagedMedia(expectedTaskIDsByContainer: [URL: Set<UUID>],
                                   alsoClearCaches: Bool = false) async throws -> StorageCleanupOutcome {
        guard !expectedTaskIDsByContainer.isEmpty else {
            return StorageCleanupOutcome(removedCount: 0, reclaimedBytes: 0, skippedReasons: [], fileFailures: [], associationFailures: [])
        }
        let fresh = try await scan()
        let byContainer = Dictionary(uniqueKeysWithValues: fresh.managedMedia.map { ($0.containerURL.standardizedFileURL, $0) })
        let cacheByMediaID = Dictionary(grouping: fresh.processingCaches, by: \.mediaID)
        let appSupport = applicationSupport
        let managed = managedMedia

        var removed = 0
        var reclaimed: Int64 = 0
        var skips: [String] = []
        var fileFailures: [String] = []
        var assocFailures: [String] = []
        var removedContainers = Set<URL>()
        var removedMediaIDs = Set<UUID>()

        for (rawContainer, confirmedTaskIDs) in expectedTaskIDsByContainer {
            let key = rawContainer.standardizedFileURL
            guard let entry = byContainer[key] else { continue }
            if let reason = currentManagedMediaProtection(for: entry) {
                skips.append(Self.skipMessage(name: entry.fileName, reason: reason))
                continue
            }
            let currentTaskIDs = entry.referencedTaskIDs
            if !currentTaskIDs.isSubset(of: confirmedTaskIDs) {
                skips.append(String(localized: "“\(entry.fileName)”新增了任务引用，已跳过，请重新扫描后确认。", bundle: voxlineLocalizationBundle))
                continue
            }
            let removal = await Task.detached(priority: .utility) {
                LocalMediaStore.removeManagedContainer(
                    entry.containerURL,
                    associationRecords: entry.associationRecordURLs,
                    applicationSupport: appSupport,
                    managedMedia: managed
                )
            }.value
            if removal.removedContainer {
                removed += 1
                reclaimed += entry.byteCount
                removedContainers.insert(key)
                removedMediaIDs.formUnion(entry.referencedMediaIDs)
            }
            if let fileFailure = removal.fileFailure { fileFailures.append(fileFailure) }
            assocFailures.append(contentsOf: removal.associationFailures)
        }

        if alsoClearCaches, !removedMediaIDs.isEmpty {
            let stillManagedMediaIDs = Set(
                fresh.managedMedia
                    .filter { !removedContainers.contains($0.containerURL.standardizedFileURL) }
                    .flatMap(\.referencedMediaIDs)
            )
            for mediaID in removedMediaIDs where !stillManagedMediaIDs.contains(mediaID) {
                for cache in cacheByMediaID[mediaID] ?? [] {
                    let outcome = await deleteCacheEntry(cache)
                    if outcome.removed {
                        removed += 1
                        reclaimed += cache.byteCount
                    }
                    if let skip = outcome.skippedReason { skips.append(skip) }
                    if let error = outcome.failure { fileFailures.append(error) }
                }
            }
        }

        if !removedMediaIDs.isEmpty {
            NotificationCenter.default.post(
                name: .localMediaAssociationsDidChange,
                object: nil,
                userInfo: ["removedMediaIDs": removedMediaIDs]
            )
        }
        return StorageCleanupOutcome(
            removedCount: removed, reclaimedBytes: reclaimed,
            skippedReasons: skips, fileFailures: fileFailures, associationFailures: assocFailures
        )
    }

    // MARK: - Action 3: Clean Unused Files

    public func cleanUnusedFiles(managedContainers: Set<URL>,
                                 caches selectedCaches: Set<ProcessingCacheEntry.ID>,
                                 associations: Set<URL>) async throws -> StorageCleanupOutcome {
        guard !managedContainers.isEmpty || !selectedCaches.isEmpty || !associations.isEmpty else {
            return StorageCleanupOutcome(removedCount: 0, reclaimedBytes: 0, skippedReasons: [], fileFailures: [], associationFailures: [])
        }
        let fresh = try await scan()
        guard fresh.isReferenceGraphComplete else {
            return StorageCleanupOutcome(
                removedCount: 0, reclaimedBytes: 0,
                skippedReasons: [String(localized: "任务或媒体关联扫描不完整，已取消未使用文件清理。", bundle: voxlineLocalizationBundle)],
                fileFailures: [], associationFailures: []
            )
        }
        let unusedMediaByURL = Dictionary(uniqueKeysWithValues: fresh.unusedManagedMedia.map { ($0.containerURL.standardizedFileURL, $0) })
        let unusedCacheByID = Dictionary(uniqueKeysWithValues: fresh.unusedCaches.map { ($0.id, $0) })
        let unusedAssocByURL = Dictionary(uniqueKeysWithValues: fresh.orphanedAssociations.map { ($0.recordURL.standardizedFileURL, $0) })
        let appSupport = applicationSupport
        let managed = managedMedia

        var removed = 0
        var reclaimed: Int64 = 0
        var skips: [String] = []
        var fileFailures: [String] = []
        var assocFailures: [String] = []
        var alreadyDeletedAssociations = Set<URL>()

        for raw in managedContainers {
            let key = raw.standardizedFileURL
            guard let entry = unusedMediaByURL[key] else {
                skips.append(String(localized: "“\(raw.lastPathComponent)”状态已变化，已跳过。", bundle: voxlineLocalizationBundle))
                continue
            }
            if let reason = currentManagedMediaProtection(for: entry) {
                skips.append(Self.skipMessage(name: entry.fileName, reason: reason))
                continue
            }
            let removal = await Task.detached(priority: .utility) {
                LocalMediaStore.removeManagedContainer(
                    entry.containerURL,
                    associationRecords: entry.associationRecordURLs,
                    applicationSupport: appSupport,
                    managedMedia: managed
                )
            }.value
            if removal.removedContainer {
                removed += 1
                reclaimed += entry.byteCount
                for url in entry.associationRecordURLs { alreadyDeletedAssociations.insert(url.standardizedFileURL) }
            }
            if let failure = removal.fileFailure { fileFailures.append(failure) }
            assocFailures.append(contentsOf: removal.associationFailures)
        }

        for cacheID in selectedCaches {
            guard let entry = unusedCacheByID[cacheID] else {
                skips.append(String(localized: "缓存项状态已变化，已跳过。", bundle: voxlineLocalizationBundle))
                continue
            }
            let outcome = await deleteCacheEntry(entry)
            if outcome.removed {
                removed += 1
                reclaimed += entry.byteCount
            }
            if let skip = outcome.skippedReason { skips.append(skip) }
            if let failure = outcome.failure { fileFailures.append(failure) }
        }

        let remainingAssoc = associations.compactMap { raw -> OrphanedAssociationEntry? in
            let key = raw.standardizedFileURL
            guard !alreadyDeletedAssociations.contains(key) else { return nil }
            return unusedAssocByURL[key]
        }
        if !remainingAssoc.isEmpty {
            let assocResult = await Task.detached(priority: .utility) {
                LocalMediaStore.removeOrphanedAssociations(remainingAssoc.map(\.recordURL), applicationSupport: appSupport)
            }.value
            removed += assocResult.removed
            let failedNames = Set(assocResult.failures.compactMap { $0.split(separator: "：").first.map(String.init) })
            for item in remainingAssoc where !failedNames.contains(item.recordURL.lastPathComponent) {
                reclaimed += item.byteCount
            }
            assocFailures.append(contentsOf: assocResult.failures)
        }

        return StorageCleanupOutcome(removedCount: removed, reclaimedBytes: reclaimed,
                                     skippedReasons: skips, fileFailures: fileFailures, associationFailures: assocFailures)
    }

    // MARK: - Read-Only Inventory Builder

    nonisolated private static func buildInventory(snapshot: RuntimeSnapshot,
                                                   applicationSupport: URL,
                                                   caches: URL,
                                                   managedMedia: ManagedMediaStore) throws -> LocalStorageInventory {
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
        } catch {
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
        let associationSnapshot = LocalMediaStore.inspectAssociations(applicationSupport: applicationSupport, managedMedia: managedMedia)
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
            let measurement = measureDirectory(dir, globalSeenIDs: &seenManagedFileIDs)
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
                    || snapshot.queueTaskID == pair.task.id && snapshot.scheduledMediaIDs.contains(pair.item.id)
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
                let measurement = measureDirectory(dir, globalSeenIDs: &seenCacheFileIDs)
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
                let hasPendingRecovery = kind == .transcription && pairs.contains { pair in
                    guard let checkpoint = pair.item.checkpoint, !checkpoint.transcriptionSettled else { return false }
                    return checkpoint.chunks.contains { chunk in
                        switch chunk.state {
                        case .failed(_, .some), .cancelled(.some), .skipped(_, .some): true
                        default: false
                        }
                    }
                }

                let protection: StorageProtectionReason?
                if isQueuedOrRunning {
                    protection = .queuedOrRunning
                } else if hasPendingRecovery {
                    protection = .pendingRecoveryEvidence
                } else if refs.isEmpty && !taskScanComplete {
                    protection = .incompleteScan
                } else {
                    protection = nil
                }

                let isUnused = isReferenceGraphComplete && refs.isEmpty && protection == nil
                cacheEntries.append(ProcessingCacheEntry(
                    id: .init(kind: kind, mediaID: mediaID),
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
        if isReferenceGraphComplete {
            let unusedManagedAssociationURLs = Set(
                managedEntries.filter(\.isUnused).flatMap(\.associationRecordURLs).map(\.standardizedFileURL)
            )
            for record in associationSnapshot.records {
                guard !unusedManagedAssociationURLs.contains(record.recordURL.standardizedFileURL) else { continue }
                if let container = record.managedContainer, snapshot.activeLeases.contains(container.standardizedFileURL) {
                    continue
                }
                let isReferenced = (itemsByMediaID[record.mediaID] ?? []).contains { pair in
                    pair.item.media?.matchesContent(of: record.identity) == true
                }
                if record.isMissingFile || !isReferenced {
                    let bytes = fileAllocatedBytes(record.recordURL)
                    orphanedAssociations.append(OrphanedAssociationEntry(
                        recordURL: record.recordURL.standardizedFileURL,
                        mediaID: record.mediaID,
                        fileName: record.identity.fileName,
                        byteCount: bytes,
                        isMissingFile: record.isMissingFile
                    ))
                }
            }
        }

        // 6. Read-only category totals: Whisper models & local task documents.
        var modelSeenIDs = Set<AnyHashable>()
        let modelsRoot = applicationSupport.appendingPathComponent("Voxline/Models", isDirectory: true)
        let modelsMeasurement = measureDirectory(modelsRoot, globalSeenIDs: &modelSeenIDs, ignoreMissingRoot: true)
        if let error = modelsMeasurement.warning {
            categoryScanFailed = true
            warnings.append(error)
        }

        var taskSeenIDs = Set<AnyHashable>()
        let tasksMeasurement = measureDirectory(snapshot.taskContext.tasksDirectory, globalSeenIDs: &taskSeenIDs, ignoreMissingRoot: true)
        if let error = tasksMeasurement.warning {
            categoryScanFailed = true
            warnings.append(error)
        }

        let availableDiskBytes = availableCapacity(for: applicationSupport)
        let isTotalComplete = isReferenceGraphComplete && !categoryScanFailed

        return LocalStorageInventory(
            managedMedia: managedEntries,
            processingCaches: cacheEntries,
            orphanedAssociations: orphanedAssociations,
            managedMediaBytes: totalManagedBytes,
            processingCacheBytes: totalCacheBytes,
            modelBytes: modelsMeasurement.uniqueAddedBytes,
            taskDocumentsBytes: tasksMeasurement.uniqueAddedBytes,
            availableDiskBytes: availableDiskBytes,
            hasUndownloadedCloudTask: hasUndownloadedCloudTask,
            warnings: warnings,
            isReferenceGraphComplete: isReferenceGraphComplete,
            isTotalComplete: isTotalComplete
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
                                                     globalSeenIDs: inout Set<AnyHashable>,
                                                     ignoreMissingRoot: Bool = false) -> DirectoryMeasurement {
        var result = DirectoryMeasurement()
        let rootValues = try? root.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        if rootValues?.isSymbolicLink == true { return result }
        guard FileManager.default.fileExists(atPath: root.path) else {
            if !ignoreMissingRoot { return result }
            return result
        }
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

        for case let item as URL in enumerator {
            guard let values = try? item.resourceValues(forKeys: Set(keys)) else { continue }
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
        case .pendingRecoveryEvidence: String(localized: "“\(name)”包含待恢复转写证据，已跳过。", bundle: voxlineLocalizationBundle)
        case .incompleteScan: String(localized: "任务或媒体关联扫描不完整，已跳过“\(name)”。", bundle: voxlineLocalizationBundle)
        }
    }
}
