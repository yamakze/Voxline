import Foundation
import Testing
@testable import VoxlineCore
@testable import VoxlineMedia
@testable import VoxlineWorkflow

/// Hold the real coordinated write before its accessor can replace the destination.
private final class WriteBarrier: NSObject, NSFilePresenter, Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue = OperationQueue()
    let entered = DispatchSemaphore(value: 0)
    let proceed = DispatchSemaphore(value: 0)

    init(_ url: URL) { presentedItemURL = url }

    func relinquishPresentedItem(toWriter writer: @escaping @Sendable ((@Sendable () -> Void)?) -> Void) {
        entered.signal()
        if proceed.wait(timeout: .now() + 15) == .timedOut { Issue.record("Timed out waiting for coordinated write") }
        writer(nil)
    }

    func waitForWriter() async throws {
        let arrived = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: self.entered.wait(timeout: .now() + 5) == .success) }
        }
        try #require(arrived)
    }
}

private struct SyncRNG {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state ^= state >> 12; state ^= state << 25; state ^= state >> 27
        return state &* 2_685_821_657_736_338_717
    }
    mutating func int(in range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1))
    }
}

@Suite("Sync & ubiquitous path property invariants")
struct SyncPropertyTests {
    @Test func ubiquitousPathBijectionAndIdempotenceHoldAcross200RandomNames() {
        var rng = SyncRNG(seed: 0x57AC_0001)
        let dir = URL(fileURLWithPath: "/tmp/voxline-sync-dir", isDirectory: true)
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789-_ 中文.test")
        let exts = ["voxline", "mp4", "m4a", "mov", ""]

        for _ in 0..<200 {
            let len = rng.int(in: 1...24)
            var base = String((0..<len).map { _ in chars[rng.int(in: 0...(chars.count - 1))] })
            while base.hasPrefix(".") || base.isEmpty { base = "a" + base }
            if base.hasSuffix(".icloud") { base += "_x" }
            let ext = exts[rng.int(in: 0...(exts.count - 1))]
            let name = ext.isEmpty ? base : "\(base).\(ext)"
            let logical = dir.appendingPathComponent(name).standardizedFileURL

            let placeholder = UbiquitousPath.placeholderURL(for: logical)
            #expect(UbiquitousPath.isPlaceholder(placeholder))
            #expect(!UbiquitousPath.isPlaceholder(logical))
            // Algebraic bijection: logical(placeholder(u)) == u
            #expect(UbiquitousPath.logicalURL(for: placeholder) == logical)
            // Idempotence: logical(logical(u)) == logical(u) and placeholder(placeholder(u)) == placeholder(u)
            #expect(UbiquitousPath.logicalURL(for: logical) == logical)
            #expect(UbiquitousPath.placeholderURL(for: placeholder) == placeholder)
        }
    }

    @Test @MainActor func concurrentEditsDuringAsyncPublishPreserveLatestStateWithoutFalseConflicts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxline-sync-prop-\(UUID())", isDirectory: true)
        let sharedDir = root.appendingPathComponent("Tasks", isDirectory: true)
        let recoveryDir = root.appendingPathComponent("Recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let docs = try await SharedTaskDocuments.open(directory: sharedDir, recoveryDirectory: recoveryDir)
        var task = ProcessingTask(title: "v0")
        let url = sharedDir.appendingPathComponent(task.id.uuidString).appendingPathExtension("voxline")

        let first = try TaskDocumentCodec.encode(task)
        try docs.saveCheckpoint(first, to: url)
        let barrier = WriteBarrier(url)
        NSFileCoordinator.addFilePresenter(barrier)
        defer { barrier.proceed.signal(); NSFileCoordinator.removeFilePresenter(barrier) }
        let publish = Task { try await docs.publishCheckpointAsync(at: url) }
        try await barrier.waitForWriter()
        task.title = "Edited while publishing"
        let newer = try TaskDocumentCodec.encode(task)
        try docs.saveCheckpoint(newer, to: url)
        barrier.proceed.signal()
        try await barrier.waitForWriter()
        let scope = try #require(FileManager.default.contentsOfDirectory(at: recoveryDir, includingPropertiesForKeys: nil).first)
        let checkpoint = scope.appendingPathComponent(url.lastPathComponent + ".checkpoint")
        #expect(try Data(contentsOf: url) == first)
        #expect(docs.pendingURLs == [url.standardizedFileURL])
        #expect(String(decoding: try Data(contentsOf: checkpoint.appendingPathComponent("metadata.json")), as: UTF8.self)
            .contains(SharedTaskDocuments.digest(of: first)))
        #expect(try Data(contentsOf: checkpoint.appendingPathComponent("latest.voxline")) == newer)
        barrier.proceed.signal()
        try await publish.value
        #expect(!FileManager.default.fileExists(atPath: checkpoint.path))
        #expect(docs.pendingURLs.isEmpty)
        #expect(docs.publicationErrors.isEmpty)
        let persisted = try await docs.readTaskAsync(url, recordSnapshot: false)
        #expect(persisted.title == task.title)
    }

    @Test @MainActor func boundedConcurrentLoadTasksMatchesSequentialRead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxline-load-prop-\(UUID())", isDirectory: true)
        let sharedDir = root.appendingPathComponent("Tasks", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let docs = try await SharedTaskDocuments.open(directory: sharedDir)
        var urls: [URL] = []
        var expectedTitles: [UUID: String] = [:]
        for i in 0..<24 {
            let task = ProcessingTask(title: "Concurrent Task \(i)")
            let url = sharedDir.appendingPathComponent(task.id.uuidString).appendingPathExtension("voxline")
            try TaskDocumentCodec.encode(task).write(to: url, options: .atomic)
            urls.append(url)
            expectedTitles[task.id] = task.title
        }

        let loaded = await docs.loadTasks(urls, maxConcurrency: 6)
        #expect(loaded.count == 24)
        for (idx, item) in loaded.enumerated() {
            #expect(item.url == urls[idx]) // order preserved
            let task = try item.result.get()
            #expect(expectedTitles[task.id] == task.title)
        }
    }

    @Test @MainActor func deleteAsyncIgnoresUnrelatedEvictedCloudPlaceholdersWithoutErrorSpam() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxline-del-prop-\(UUID())", isDirectory: true)
        let tasksDir = root.appendingPathComponent("Local", isDirectory: true)
        let sharedDir = root.appendingPathComponent("iCloud/Tasks", isDirectory: true)
        let recoveryDir = root.appendingPathComponent("Recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let docs = try await SharedTaskDocuments.open(directory: sharedDir, recoveryDirectory: recoveryDir)
        let library = TaskLibrary(tasksDirectory: tasksDir)
        try await library.connectSharedDocumentsAsync(docs)

        let localTask = ProcessingTask(title: "Delete Me")
        try library.save(localTask)
        try await library.publishSharedCheckpointsAsync()

        // Plant an unrelated evicted .icloud placeholder in the shared directory.
        let placeholder = sharedDir.appendingPathComponent(".\(UUID().uuidString).voxline.icloud")
        try Data("stub".utf8).write(to: placeholder)

        try await library.deleteAsync(taskID: localTask.id)
        #expect(library.task(for: localTask.id) == nil)
        #expect(library.errorMessage == nil)
    }

    @Test @MainActor func batchOriginalUploadDoesNotSkipAvailableDuplicateAfterUnassociatedForeignItem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxline-dedup-prop-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VoxlineMediaTests/Fixtures/multi-audio.mov")
        let inspector = MediaInspector()
        let inspection = try await inspector.inspect(fixture)
        let trackID = try #require(inspection.audioTracks.first?.id)
        let identity = try inspection.identity(audioTrackID: trackID)

        let foreignItem = TaskMediaItem(title: "Foreign First", kind: .video, source: .associated(identity))
        let localItem = TaskMediaItem(title: "Local Second", kind: .video, source: .associated(identity))
        let task = ProcessingTask(title: "Shared Source", items: [foreignItem, localItem])

        let store = LocalMediaStore(directory: root.appendingPathComponent("bookmarks", isDirectory: true))
        // Only the second item has a local bookmark on this device.
        try await store.save(mediaID: localItem.id, identity: identity, url: fixture)

        let library = TaskLibrary(tasksDirectory: root.appendingPathComponent("local", isDirectory: true))
        try library.save(task)
        let coordinator = TaskSyncCoordinator(library: library, storageURL: root.appendingPathComponent("sync.json"),
                                              mediaStore: store, inspector: inspector)
        try await coordinator.enable(folder: root.appendingPathComponent("cloud", isDirectory: true), originals: false)
        try await coordinator.setOriginalMediaSync(true)

        let uploaded = try coordinator.originalMediaURL(for: identity)
        #expect(FileManager.default.fileExists(atPath: uploaded.path))
        #expect(try Data(contentsOf: uploaded) == Data(contentsOf: fixture))
        try await coordinator.disableAsync()
    }

    @Test @MainActor func cancellingOriginalUploadAndDisablingSyncStopsQueuedAndActiveUploads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxline-cancel-upload-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VoxlineMediaTests/Fixtures/multi-audio.mov")
        let managed = ManagedMediaStore(applicationSupport: root)
        let copyA = try managed.createLeasedContainer().url.appendingPathComponent("a.mov")
        let copyB = root.appendingPathComponent("b.mov")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture, to: copyA)
        // Append a valid empty QuickTime atom so the second upload has a distinct fingerprint.
        var second = try Data(contentsOf: fixture)
        second.append(contentsOf: [0, 0, 0, 8, 102, 114, 101, 101])
        try second.write(to: copyB)

        let inspector = MediaInspector()
        let inspA = try await inspector.inspect(copyA)
        let idA = try inspA.identity(audioTrackID: #require(inspA.audioTracks.first?.id))
        let inspB = try await inspector.inspect(copyB)
        let idB = try inspB.identity(audioTrackID: #require(inspB.audioTracks.last?.id))

        let store = LocalMediaStore(directory: root.appending(path: LocalMediaStore.directoryPath), managedMedia: managed)
        let library = TaskLibrary(tasksDirectory: root.appendingPathComponent("local", isDirectory: true))
        let coordinator = TaskSyncCoordinator(library: library, storageURL: root.appendingPathComponent("sync.json"),
                                              mediaStore: store, inspector: inspector)
        try await coordinator.enable(folder: root.appendingPathComponent("cloud", isDirectory: true), originals: true)

        let itemA = TaskMediaItem(title: "A", kind: .video, source: .associated(idA))
        let itemB = TaskMediaItem(title: "B", kind: .video, source: .associated(idB))
        try await store.save(mediaID: itemA.id, identity: idA, url: copyA)
        try await store.save(mediaID: itemB.id, identity: idB, url: copyB)

        let targetA = try coordinator.originalMediaURL(for: idA)
        let targetB = try coordinator.originalMediaURL(for: idB)
        try #require(targetA != targetB)
        let barrier = WriteBarrier(targetA)
        NSFileCoordinator.addFilePresenter(barrier)
        defer { barrier.proceed.signal(); NSFileCoordinator.removeFilePresenter(barrier) }
        let taskA = ProcessingTask(title: "Task A", items: [itemA])
        let taskB = ProcessingTask(title: "Task B", items: [itemB])
        try library.save(taskA)
        try library.save(taskB)
        try await barrier.waitForWriter()
        let media = targetA.deletingLastPathComponent()
        let staged = try FileManager.default.contentsOfDirectory(at: media, includingPropertiesForKeys: nil)
        #expect(staged.count == 1 && staged[0].lastPathComponent.hasSuffix(".partial.mov"))
        // A coordinated upload protects its own source, not every local download.
        let unrelated = try managed.createLeasedContainer().url
        try Data("unused".utf8).write(to: unrelated.appendingPathComponent("extra.mov"))
        let storage = LocalStorageManager(library: library, syncCoordinator: coordinator,
                                          applicationSupport: root, caches: root, managedMedia: managed)
        let inventory = try await storage.scan()
        let source = try #require(inventory.managedMedia.first { $0.fileName == "a.mov" })
        #expect(source.protectionReason == .syncUploading)
        let removal = try await storage.cleanUnusedFiles(managedContainers: [unrelated], caches: [], associations: [])
        #expect(removal.removedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: unrelated.path))
        #expect(FileManager.default.fileExists(atPath: copyA.path))

        coordinator.cancelOriginalMediaUpload()
        barrier.proceed.signal()
        try await library.publishSharedCheckpointsAsync()
        try await coordinator.disableAsync()

        #expect(!FileManager.default.fileExists(atPath: targetA.path))
        #expect(!FileManager.default.fileExists(atPath: targetB.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: media.path).isEmpty)
        #expect(coordinator.isEnabled == false)
        #expect(coordinator.isCopyingOriginalMedia == false)
        #expect(coordinator.errorMessage == nil)
    }

    @Test @MainActor func newMediaEnqueuesDuringBatchEnableAndRetryUpload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxline-batch-append-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VoxlineMediaTests/Fixtures/multi-audio.mov")
        let baseData = try Data(contentsOf: fixture)
        func makeVariant(_ name: String, extraFreeAtoms: Int) throws -> URL {
            var data = baseData
            for _ in 0..<extraFreeAtoms { data.append(contentsOf: [0, 0, 0, 8, 102, 114, 101, 101]) }
            let url = root.appendingPathComponent(name)
            try data.write(to: url)
            return url
        }
        let inspector = MediaInspector()
        let store = LocalMediaStore(directory: root.appendingPathComponent("bookmarks", isDirectory: true))
        func makeItem(_ title: String, file: URL) async throws -> (TaskMediaItem, MediaIdentity) {
            let insp = try await inspector.inspect(file)
            let identity = try insp.identity(audioTrackID: #require(insp.audioTracks.first?.id))
            let item = TaskMediaItem(title: title, kind: .video, source: .associated(identity))
            try await store.save(mediaID: item.id, identity: identity, url: file)
            return (item, identity)
        }
        let fileA = try makeVariant("a.mov", extraFreeAtoms: 0)
        let fileB = try makeVariant("b.mov", extraFreeAtoms: 1)
        let fileC = try makeVariant("c.mov", extraFreeAtoms: 2)
        let fileD = try makeVariant("d.mov", extraFreeAtoms: 3)
        let (itemA, idA) = try await makeItem("A", file: fileA)
        let (itemB, idB) = try await makeItem("B", file: fileB)
        let (itemC, idC) = try await makeItem("C", file: fileC)
        let (itemD, idD) = try await makeItem("D", file: fileD)

        let library = TaskLibrary(tasksDirectory: root.appendingPathComponent("local", isDirectory: true))
        let coordinator = TaskSyncCoordinator(library: library, storageURL: root.appendingPathComponent("sync.json"),
                                              mediaStore: store, inspector: inspector)
        try library.save(ProcessingTask(title: "Task A", items: [itemA]))
        try await coordinator.enable(folder: root.appendingPathComponent("cloud", isDirectory: true), originals: false)

        let targetA = try coordinator.originalMediaURL(for: idA)
        let targetB = try coordinator.originalMediaURL(for: idB)
        let enableBarrier = WriteBarrier(targetA)
        NSFileCoordinator.addFilePresenter(enableBarrier)
        var enableReleased = false
        defer {
            if !enableReleased {
                NSFileCoordinator.removeFilePresenter(enableBarrier)
                enableBarrier.proceed.signal()
            }
        }
        let enabling = Task { try await coordinator.setOriginalMediaSync(true) }
        try await enableBarrier.waitForWriter()
        #expect(!coordinator.isChanging && coordinator.isCopyingOriginalMedia)
        try library.save(ProcessingTask(title: "Task B", items: [itemB]))
        NSFileCoordinator.removeFilePresenter(enableBarrier)
        enableReleased = true
        enableBarrier.proceed.signal()
        try await enabling.value
        #expect(coordinator.syncOriginalMedia)
        #expect(try Data(contentsOf: targetA) == Data(contentsOf: fileA))
        #expect(try Data(contentsOf: targetB) == Data(contentsOf: fileB))

        // Trigger a failed upload for C without renaming its inode (bookmarks follow renames on APFS).
        let bytesC = try Data(contentsOf: fileC)
        try Data("corrupted".utf8).write(to: fileC)
        try library.save(ProcessingTask(title: "Task C", items: [itemC]))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while coordinator.originalFailures.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!coordinator.originalFailures.isEmpty)
        try bytesC.write(to: fileC)

        let targetC = try coordinator.originalMediaURL(for: idC)
        let targetD = try coordinator.originalMediaURL(for: idD)
        let retryBarrier = WriteBarrier(targetC)
        NSFileCoordinator.addFilePresenter(retryBarrier)
        var retryReleased = false
        defer {
            if !retryReleased {
                NSFileCoordinator.removeFilePresenter(retryBarrier)
                retryBarrier.proceed.signal()
            }
        }
        let retrying = Task { try await coordinator.retryOriginalMediaUpload() }
        try await retryBarrier.waitForWriter()
        #expect(!coordinator.isChanging && coordinator.isCopyingOriginalMedia)
        try library.save(ProcessingTask(title: "Task D", items: [itemD]))
        NSFileCoordinator.removeFilePresenter(retryBarrier)
        retryReleased = true
        retryBarrier.proceed.signal()
        try await retrying.value
        #expect(try Data(contentsOf: targetC) == Data(contentsOf: fileC))
        #expect(try Data(contentsOf: targetD) == Data(contentsOf: fileD))
        try await coordinator.disableAsync()
    }
}
