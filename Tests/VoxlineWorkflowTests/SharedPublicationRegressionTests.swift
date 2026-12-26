import Foundation
import Testing
@testable import VoxlineCore
@testable import VoxlineWorkflow

@Suite("Shared publication and migration regression", .serialized) @MainActor
struct SharedPublicationRegressionTests {
    @Test func publicationConflictIsIsolatedToItsOwnDocument() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = TaskLibrary(tasksDirectory: root.appendingPathComponent("local"))
        let documents = try await SharedTaskDocuments.open(directory: root.appendingPathComponent("cloud"),
            recoveryDirectory: root.appendingPathComponent("recovery"))
        try await library.connectSharedDocumentsAsync(documents)
        let tasks = [ProcessingTask(title: "A"), ProcessingTask(title: "B")]
        for task in tasks { try library.save(task) }
        try await library.publishSharedCheckpointsAsync()
        for task in tasks { try library.commitCheckpoint(taskID: task.id) { $0.title += " local" } }
        let pending = documents.pendingURLs
        #expect(pending.count == 2)
        let blockedURL = try #require(pending.first)
        let healthyURL = pending[1]
        let healthyBefore = try Data(contentsOf: healthyURL)
        var remote = try TaskDocumentCodec.decode(Data(contentsOf: blockedURL))
        remote.title += " remote"
        try TaskDocumentCodec.encode(remote).write(to: blockedURL, options: .atomic)
        await #expect(throws: SharedDocumentError.changed) { try await library.publishSharedCheckpointsAsync() }
        #expect(documents.pendingURLs == [blockedURL])
        #expect(documents.publicationErrors[blockedURL] == .conflict)
        #expect(try Data(contentsOf: healthyURL) != healthyBefore)
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: healthyURL)).title.hasSuffix(" local"))
        #expect(documents.pendingURLs == [blockedURL])
    }

    @Test func invalidCloudBytesArePreservedWhileValidLocalWorkIsRestored() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = root.appendingPathComponent("local")
        let library = TaskLibrary(tasksDirectory: local)
        let directory = root.appendingPathComponent("cloud")
        let recovery = root.appendingPathComponent("recovery")
        let documents = try await SharedTaskDocuments.open(directory: directory, recoveryDirectory: recovery)
        try await library.connectSharedDocumentsAsync(documents)
        let task = ProcessingTask(title: "Complete local task")
        try library.save(task)
        try library.commitCheckpoint(taskID: task.id) { $0.title = "Saved local edit" }
        let url = try #require(library.url(for: task.id))
        try Data("broken JSON".utf8).write(to: url, options: .atomic)
        await #expect(throws: SharedDocumentError.changed) { try await library.publishSharedCheckpointsAsync() }
        #expect(documents.publicationErrors[url.standardizedFileURL] == .conflict)
        let versions = try await library.conflictVersionsAsync(taskID: task.id)
        #expect(versions.count == 1 && versions[0].origin == .localRecovery)
        #expect(!documents.versionReadErrors.isEmpty)
        let restarted = TaskLibrary(tasksDirectory: local)
        try await restarted.connectSharedDocumentsAsync(SharedTaskDocuments.open(directory: directory, recoveryDirectory: recovery))
        #expect(restarted.task(for: task.id)?.title == "Saved local edit")
        let recovered = try await restarted.conflictVersionsAsync(taskID: task.id)
        try await restarted.keepConflictVersionAsync(try #require(recovered.first).id, taskID: task.id)
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: url)).title == "Saved local edit")
        #expect(restarted.sharedDocuments?.pendingURLs.isEmpty == true)
        let enumerator = try #require(FileManager.default.enumerator(at: recovery, includingPropertiesForKeys: nil))
        let rawFiles = enumerator.allObjects.compactMap { $0 as? URL }.filter { $0.pathExtension == "voxline" }
        #expect(try rawFiles.contains { try Data(contentsOf: $0) == Data("broken JSON".utf8) })
        try await restarted.deleteAsync(taskID: task.id)
        #expect(restarted.task(for: task.id) == nil)
    }

    @Test func repeatedSyncCyclesPreserveEachDistinctBackupOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = TaskLibrary(tasksDirectory: root.appendingPathComponent("local"))
        let settings = TaskSyncCoordinator(library: library, storageURL: root.appendingPathComponent("settings.json"))
        let folder = root.appendingPathComponent("cloud")
        let task = ProcessingTask(title: "Baseline")
        try library.save(task)
        try await settings.enable(folder: folder, originals: false)
        try library.commitCheckpoint(taskID: task.id, publishingImmediately: true) { $0.title = "Intermediate" }
        try await settings.disableAsync()
        #expect(library.entries.contains { $0.title.hasPrefix("Baseline") })
        try await settings.enable(folder: folder, originals: false)
        let backups = try FileManager.default.contentsOfDirectory(at: library.backupsDirectory.appendingPathComponent(task.id.uuidString), includingPropertiesForKeys: nil)
            .map { try TaskDocumentCodec.decode(Data(contentsOf: $0)) }
        #expect(backups.contains { $0.id == task.id && $0.title == "Intermediate" })
        try library.commitCheckpoint(taskID: task.id, publishingImmediately: true) { $0.title = "Latest" }
        try await settings.disableAsync()
        #expect(library.task(for: task.id)?.title == "Latest")
        #expect(library.entries.filter { $0.title.hasPrefix("Intermediate") }.count == 1)
        #expect(library.entries.filter { $0.title.hasPrefix("Baseline") }.count == 1)
    }

    @Test func syncModeChangesKeepLocalOrderAcrossRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = root.appendingPathComponent("local")
        let library = TaskLibrary(tasksDirectory: local)
        let settings = TaskSyncCoordinator(library: library, storageURL: root.appendingPathComponent("settings.json"))
        let a = ProcessingTask(title: "A"), z = ProcessingTask(title: "Z")
        try library.save(a); try library.save(z)
        let requested = [z.id.uuidString, a.id.uuidString]
        try library.reorder(entryIDs: requested)
        #expect(library.entries.map(\.taskID) == [z.id, a.id])
        try await settings.enable(folder: root.appendingPathComponent("cloud"), originals: false)
        #expect(library.entries.map(\.taskID) == [z.id, a.id])
        try library.reorder(entryIDs: requested)
        try await settings.disableAsync()
        #expect(library.entries.map(\.taskID) == [z.id, a.id])
        #expect(TaskLibrary(tasksDirectory: local).entries.map(\.taskID) == [z.id, a.id])
    }

    @Test func retryCompletesPublicationAfterRecoveryCleanupFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = TaskLibrary(tasksDirectory: root.appendingPathComponent("local"))
        let settings = TaskSyncCoordinator(library: library, storageURL: root.appendingPathComponent("settings.json"))
        let task = ProcessingTask(title: "Before")
        try library.save(task)
        try await settings.enable(folder: root.appendingPathComponent("cloud"), originals: false)
        let url = try #require(library.url(for: task.id))
        let key = url.standardizedFileURL
        let documents = try #require(library.sharedDocuments)
        try library.commitCheckpoint(taskID: task.id) { $0.title = "Pending local edit" }
        // Cloud publication succeeds but recovery cleanup fails, regardless of runner permissions.
        let recovery = library.tasksDirectory.appendingPathComponent("SyncRecovery", isDirectory: true)
        let backup = root.appendingPathComponent("recovery-backup", isDirectory: true)
        try FileManager.default.moveItem(at: recovery, to: backup)
        await #expect(throws: (any Error).self) { try await library.publishSharedCheckpointsAsync() }
        guard case .failed = try #require(documents.publicationErrors[key]) else {
            Issue.record("Recovery cleanup failure must remain visible as a publication error")
            return
        }
        #expect(documents.pendingURLs == [key])
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: url)).title == "Pending local edit")
        try FileManager.default.moveItem(at: backup, to: recovery)
        try await settings.retryPublicationAsync()
        #expect(documents.pendingURLs.isEmpty)
        #expect(documents.publicationErrors[key] == nil)
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: url)).title == "Pending local edit")
        try await settings.disableAsync()
    }


    @Test func rejoiningDivergedTasksKeepsBothAndFailedSwitchRetainsConnection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = TaskLibrary(tasksDirectory: root.appendingPathComponent("local"))
        let folder = root.appendingPathComponent("cloud")
        let storage = root.appendingPathComponent("sync.json")
        let sync = TaskSyncCoordinator(library: library, storageURL: storage)
        var task = ProcessingTask(title: "Cloud")
        try library.save(task)
        try await sync.enable(folder: folder, originals: false)
        try await sync.disableAsync()
        task.title = "Offline"
        try library.save(task)
        try await sync.enable(folder: folder, originals: false)
        let url = try #require(library.url(for: task.id))
        #expect(library.sharedDocuments?.contains(url) == true)
        #expect(sync.fileStates[url.standardizedFileURL] == .conflict)
        let versions = try await library.conflictVersionsAsync(taskID: task.id)
        #expect(Set(versions.map(\.task.title)) == ["Cloud", "Offline"])
        let local = try #require(versions.first { $0.origin == .localRecovery })
        try await library.keepConflictVersionAsync(local.id, taskID: task.id)
        #expect(library.task(for: task.id)?.title == "Offline")
        let old = try Data(contentsOf: storage)
        let invalid = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: invalid, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: invalid.appendingPathComponent("repository.json"))
        await #expect(throws: SharedDocumentError.invalidRepository) { try await sync.enable(folder: invalid, originals: false) }
        #expect(sync.isEnabled && sync.folderURL == folder)
        #expect(try Data(contentsOf: storage) == old)
        try await sync.disableAsync()
    }

    @Test func recoveryFollowsRenamedFolderAndIsolatesDamagedRecord() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("cloud")
        let recovery = root.appendingPathComponent("recovery")
        let documents = try await SharedTaskDocuments.open(directory: folder.appendingPathComponent("Tasks"), recoveryDirectory: recovery)
        let task = ProcessingTask(title: "Pending")
        let url = documents.directory.appendingPathComponent("\(task.id).voxline")
        try documents.saveCheckpoint(TaskDocumentCodec.encode(task), to: url)
        let scope = try #require(fm.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil).first)
        let invalid = scope.appendingPathComponent("bad.voxline.checkpoint")
        try fm.createDirectory(at: invalid, withIntermediateDirectories: false)
        let renamed = root.appendingPathComponent("renamed")
        try fm.moveItem(at: folder, to: renamed)
        let reopened = try await SharedTaskDocuments.open(directory: renamed.appendingPathComponent("Tasks"), recoveryDirectory: recovery)
        #expect(reopened.recoveryFailures.count == 1)
        let target = try #require(reopened.pendingURLs.first)
        try await reopened.publishCheckpointAsync(at: target)
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: target)) == task)
        #expect(fm.fileExists(atPath: invalid.path))
    }

    @Test func failedStartupRetriesBookmarkAndDoesNotBlockValidTasks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = root.appendingPathComponent("local")
        let library = TaskLibrary(tasksDirectory: local)
        let storage = root.appendingPathComponent("sync.json")
        let folder = root.appendingPathComponent("shared")
        let sync = TaskSyncCoordinator(library: library, storageURL: storage)
        try library.save(ProcessingTask(title: "OK"))
        try Data(#"{"formatVersion":9}"#.utf8).write(to: local.appendingPathComponent("old.voxline"))
        await library.refresh()
        #expect(sync.skippedTasks.count == 1)
        try await sync.enable(folder: folder, originals: false)
        let saved = try Data(contentsOf: storage)
        try await sync.disableAsync()
        try Data("bad".utf8).write(to: storage)
        let restarted = TaskSyncCoordinator(library: library, storageURL: storage)
        await restarted.restoreAsync()
        #expect(restarted.needsReconnect)
        try saved.write(to: storage)
        try await restarted.retryPublicationAsync()
        #expect(restarted.isEnabled && !restarted.needsReconnect)
        #expect(library.entries.contains { $0.task?.title == "OK" })
        try await restarted.disableAsync()
    }

    @Test func failedMigrationLeavesNoBlockingRecoveryCheckpoint() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = TaskLibrary(tasksDirectory: root.appendingPathComponent("local"))
        let folder = root.appendingPathComponent("cloud")
        let sync = TaskSyncCoordinator(library: library, storageURL: root.appendingPathComponent("sync.json"))
        var first = ProcessingTask(title: "Cloud")
        let second = ProcessingTask(title: "Second")
        try library.save(second)
        try library.save(first)
        try await sync.enable(folder: folder, originals: false)
        try await sync.disableAsync()

        first.title = "Offline v1"
        try library.save(first)
        let secondCloud = folder.appendingPathComponent("Tasks/\(second.id).voxline")
        try FileManager.default.removeItem(at: secondCloud)
        try Data().write(to: UbiquitousPath.placeholderURL(for: secondCloud))
        await #expect(throws: SharedDocumentError.downloadRequired) {
            try await sync.enable(folder: folder, originals: false)
        }
        #expect(!sync.isEnabled)

        first.title = "Offline v2"
        try library.save(first)
        try FileManager.default.removeItem(at: UbiquitousPath.placeholderURL(for: secondCloud))
        try TaskDocumentCodec.encode(second).write(to: secondCloud, options: .atomic)
        try await sync.enable(folder: folder, originals: false)
        #expect(sync.isEnabled)
        let versions = try await library.conflictVersionsAsync(taskID: first.id)
        #expect(Set(versions.map(\.task.title)) == ["Cloud", "Offline v2"])
        let local = try #require(versions.first { $0.origin == .localRecovery })
        try await library.keepConflictVersionAsync(local.id, taskID: first.id)
        try await sync.disableAsync()
    }

    @Test func disableRejectsConcurrentEditWithoutLosingChanges() async throws {
        final class ReadBarrier: NSObject, NSFilePresenter, Sendable {
            let presentedItemURL: URL?
            let presentedItemOperationQueue = OperationQueue()
            let entered = DispatchSemaphore(value: 0)
            let proceed = DispatchSemaphore(value: 0)
            init(_ url: URL) { presentedItemURL = url }
            func relinquishPresentedItem(toReader reader: @escaping @Sendable ((@Sendable () -> Void)?) -> Void) {
                entered.signal()
                if proceed.wait(timeout: .now() + 15) == .timedOut { Issue.record("Timed out waiting for coordinated read") }
                reader(nil)
            }
            func waitForReader() async throws {
                let arrived = await withCheckedContinuation { continuation in
                    DispatchQueue.global().async { continuation.resume(returning: self.entered.wait(timeout: .now() + 5) == .success) }
                }
                try #require(arrived)
            }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = TaskLibrary(tasksDirectory: root.appendingPathComponent("local"))
        let folder = root.appendingPathComponent("cloud")
        let sync = TaskSyncCoordinator(library: library, storageURL: root.appendingPathComponent("sync.json"))
        let first = ProcessingTask(title: "First")
        let second = ProcessingTask(title: "Second")
        try library.save(second)
        try library.save(first)
        try await sync.enable(folder: folder, originals: false)
        try await library.publishSharedCheckpointsAsync()
        let orderedShared = library.entries.filter { $0.url.map { library.sharedDocuments?.contains($0) == true } == true }
        try #require(orderedShared.count == 2)
        let restoredFirst = try #require(orderedShared[0].task)
        let blockedSecondURL = try #require(orderedShared[1].url)
        let barrier = ReadBarrier(blockedSecondURL)
        NSFileCoordinator.addFilePresenter(barrier)
        var released = false
        defer {
            if !released {
                NSFileCoordinator.removeFilePresenter(barrier)
                barrier.proceed.signal()
            }
        }
        let disabling = Task { try await sync.disableAsync() }
        try await barrier.waitForReader()
        try library.commitCheckpoint(taskID: restoredFirst.id) { $0.title = "Edited while disabling" }
        NSFileCoordinator.removeFilePresenter(barrier)
        released = true
        barrier.proceed.signal()
        await #expect(throws: SharedDocumentError.changed) { try await disabling.value }
        #expect(sync.isEnabled)
        #expect(library.task(for: restoredFirst.id)?.title == "Edited while disabling")
        try await sync.disableAsync()
        #expect(!sync.isEnabled)
        #expect(library.task(for: restoredFirst.id)?.title == "Edited while disabling")
    }
}
