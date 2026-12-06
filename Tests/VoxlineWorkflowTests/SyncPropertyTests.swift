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
}
