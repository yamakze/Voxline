import Foundation
import Testing
@testable import VoxlineCore
@testable import VoxlineMedia
@testable import VoxlineWorkflow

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

        // Interleave rapid local checkpoint saves with concurrent async publishes.
        for version in 1...15 {
            task.title = "v\(version)"
            let data = try TaskDocumentCodec.encode(task)
            try docs.saveCheckpoint(data, to: url)
            async let pubA: Void = docs.publishCheckpointAsync(at: url)
            if version % 2 == 0 {
                task.title = "v\(version)-concurrent"
                try docs.saveCheckpoint(try TaskDocumentCodec.encode(task), to: url)
            }
            try await pubA
        }

        // Flush any trailing pending edit.
        try await docs.publishCheckpointAsync(at: url)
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
        let library = TaskLibrary(tasksDirectory: tasksDir, asyncPublication: true)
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

        let foreignItem = TaskMediaItem(title: "Foreign First", kind: .video, source: .localFile(fileName: identity.fileName), media: identity)
        let localItem = TaskMediaItem(title: "Local Second", kind: .video, source: .localFile(fileName: identity.fileName), media: identity)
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
        let copyA = root.appendingPathComponent("a.mov")
        let copyB = root.appendingPathComponent("b.mov")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture, to: copyA)
        try FileManager.default.copyItem(at: fixture, to: copyB)

        let inspector = MediaInspector()
        let inspA = try await inspector.inspect(copyA)
        let idA = try inspA.identity(audioTrackID: #require(inspA.audioTracks.first?.id))
        let inspB = try await inspector.inspect(copyB)
        let idB = try inspB.identity(audioTrackID: #require(inspB.audioTracks.last?.id))

        let store = LocalMediaStore(directory: root.appendingPathComponent("bookmarks", isDirectory: true))
        let library = TaskLibrary(tasksDirectory: root.appendingPathComponent("local", isDirectory: true), asyncPublication: true)
        let coordinator = TaskSyncCoordinator(library: library, storageURL: root.appendingPathComponent("sync.json"),
                                              mediaStore: store, inspector: inspector)
        try await coordinator.enable(folder: root.appendingPathComponent("cloud", isDirectory: true), originals: true)

        let itemA = TaskMediaItem(title: "A", kind: .video, source: .localFile(fileName: idA.fileName), media: idA)
        let itemB = TaskMediaItem(title: "B", kind: .video, source: .localFile(fileName: idB.fileName), media: idB)
        try await store.save(mediaID: itemA.id, identity: idA, url: copyA)
        try await store.save(mediaID: itemB.id, identity: idB, url: copyB)

        // Rapidly enqueue upload A then upload B, then cancel and disable sync immediately.
        let taskA = ProcessingTask(title: "Task A", items: [itemA])
        let taskB = ProcessingTask(title: "Task B", items: [itemB])
        try library.save(taskA)
        try library.save(taskB)
        coordinator.cancelOriginalMediaUpload()
        try await library.publishSharedCheckpointsAsync()
        try await coordinator.disableAsync()

        #expect(coordinator.isEnabled == false)
        #expect(coordinator.isCopyingOriginalMedia == false)
        #expect(coordinator.errorMessage == nil)
    }
}
