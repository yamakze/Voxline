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

}
