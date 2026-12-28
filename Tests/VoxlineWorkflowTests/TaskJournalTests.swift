import Foundation
import Testing
@testable import VoxlineCore
@testable import VoxlineWorkflow

@Suite("Task journal crash recovery and idempotent compaction", .serialized)
@MainActor
struct TaskJournalTests {
    private func makeTask(cues count: Int = 10) throws -> ProcessingTask {
        let media = try MediaIdentity(fileName: "clip.mp4", byteCount: 1024,
            fingerprint: String(repeating: "a", count: 64), durationMilliseconds: Int64(count * 1000), audioTrackID: 1)
        let item = TaskMediaItem(title: "Clip", kind: .video, source: .associated(media))
        let settings = try TranslationSettings(baseURL: URL(string: "https://api.example/v1")!,
            modelID: "model", targetLanguage: "zh-Hans", serviceID: UUID(), batchSize: 5)
        var task = ProcessingTask(title: "Journal Task", items: [item],
            parameters: .init(transcription: .whisperKitBaseline, translation: settings))
        let entries = (0..<count).map { i in
            SubtitleImportEntry(startMilliseconds: Int64(i * 1000), endMilliseconds: Int64((i + 1) * 1000), text: "Line \(i)")
        }
        try task.importOriginalSubtitles(mediaID: item.id, entries: entries, origin: .file(name: "clip.srt"), comparedTo: item)
        for i in task.items[0].cues.indices {
            task.items[0].cues[i].translation = .succeeded(text: "初始 \(i)", sourceRevision: 1)
        }
        task.items[0].status = .completed
        return task
    }

    @Test func tornTailRecordIsDroppedWhileEarlierEditsRecoverCleanly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let base = try makeTask()
        let snapshotURL = root.appendingPathComponent("\(base.id.uuidString).voxline")
        let journalURL = root.appendingPathComponent(".journals/\(base.id.uuidString).journal")
        let baseData = try TaskDocumentCodec.encode(base)
        try baseData.write(to: snapshotURL, options: .atomic)
        let baseDigest = TaskJournal.digest(of: baseData)

        var current = base
        for i in 0..<5 {
            let prev = current
            let orig = current.items[0].cues[i]
            try current.items[0].editSubtitle(comparedTo: orig, sourceText: orig.sourceText, translationText: "修改 \(i)")
            let delta = try #require(TaskDocumentDelta.diff(from: prev, to: current))
            let line = try TaskJournal.encodeDeltaLine(delta, seq: UInt64(i + 1))
            try TaskJournal.appendEncodedDelta(line, baseDigest: baseDigest, to: journalURL)
        }
        var raw = try Data(contentsOf: journalURL)
        raw.removeLast(25)
        try raw.write(to: journalURL)

        let recovered = try TaskJournal.recover(snapshotURL: snapshotURL, journalURL: journalURL)
        #expect(recovered.hasPendingEntries && !recovered.isConflict && recovered.entryCount == 4)
        #expect(recovered.task.items[0].cues[3].translation == .succeeded(text: "修改 3", sourceRevision: 1))
        #expect(recovered.task.items[0].cues[4].translation == .succeeded(text: "初始 4", sourceRevision: 1))
    }

    @Test func crashBeforeAndAfterSnapshotSwapRecoversIdempotentlyWithoutReplayingCompactedWork() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let base = try makeTask()
        let snapshotURL = root.appendingPathComponent("\(base.id.uuidString).voxline")
        let journalURL = root.appendingPathComponent(".journals/\(base.id.uuidString).journal")
        let baseData = try TaskDocumentCodec.encode(base)
        try baseData.write(to: snapshotURL, options: .atomic)
        let baseDigest = TaskJournal.digest(of: baseData)

        var after5 = base
        for i in 0..<5 {
            let prev = after5
            let orig = after5.items[0].cues[i]
            try after5.items[0].editSubtitle(comparedTo: orig, sourceText: orig.sourceText, translationText: "编辑 \(i)")
            let delta = try #require(TaskDocumentDelta.diff(from: prev, to: after5))
            try TaskJournal.appendEncodedDelta(try TaskJournal.encodeDeltaLine(delta, seq: UInt64(i + 1)),
                                               baseDigest: baseDigest, to: journalURL)
        }

        // Crash after writing commitSnapshot marker but BEFORE atomic snapshot swap.
        let (staged, targetDigest) = try TaskJournal.stageSnapshot(after5, alongside: snapshotURL)
        try TaskJournal.appendCommitMarker(targetDigest: targetDigest, compactedSeq: 5, seq: 6, to: journalURL)
        let beforeSwap = try TaskJournal.recover(snapshotURL: snapshotURL, journalURL: journalURL)
        #expect(beforeSwap.task == after5 && beforeSwap.hasPendingEntries && beforeSwap.entryCount == 5)

        // Crash AFTER atomic snapshot swap, BEFORE journal cleanup.
        #expect(rename(staged.path, snapshotURL.path) == 0)
        #expect(FileManager.default.fileExists(atPath: journalURL.path))
        let afterSwap = try TaskJournal.recover(snapshotURL: snapshotURL, journalURL: journalURL)
        #expect(afterSwap.task == after5 && !afterSwap.hasPendingEntries && !afterSwap.isConflict)
        #expect(!FileManager.default.fileExists(atPath: journalURL.path))
        // Subsequent reopen is clean and identical.
        let clean = try TaskJournal.recover(snapshotURL: snapshotURL, journalURL: journalURL)
        #expect(clean.task == after5 && !clean.hasPendingEntries)
    }

    @Test func concurrentEditAfterSnapshotSwapReplaysOnlyTrailingDeltaAndRotatesJournal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let base = try makeTask()
        let snapshotURL = root.appendingPathComponent("\(base.id.uuidString).voxline")
        let journalURL = root.appendingPathComponent(".journals/\(base.id.uuidString).journal")
        let baseData = try TaskDocumentCodec.encode(base)
        try baseData.write(to: snapshotURL, options: .atomic)
        let baseDigest = TaskJournal.digest(of: baseData)

        var after3 = base
        for i in 0..<3 {
            let prev = after3
            let orig = after3.items[0].cues[i]
            try after3.items[0].editSubtitle(comparedTo: orig, sourceText: orig.sourceText, translationText: "批次 \(i)")
            let delta = try #require(TaskDocumentDelta.diff(from: prev, to: after3))
            try TaskJournal.appendEncodedDelta(try TaskJournal.encodeDeltaLine(delta, seq: UInt64(i + 1)),
                                               baseDigest: baseDigest, to: journalURL)
        }
        let (staged, targetDigest) = try TaskJournal.stageSnapshot(after3, alongside: snapshotURL)
        try TaskJournal.appendCommitMarker(targetDigest: targetDigest, compactedSeq: 3, seq: 4, to: journalURL)
        #expect(rename(staged.path, snapshotURL.path) == 0)

        // New edit arrives after snapshot swap, then process crashes before journal rotation/cleanup.
        var after4 = after3
        let orig3 = after4.items[0].cues[3]
        try after4.items[0].editSubtitle(comparedTo: orig3, sourceText: orig3.sourceText, translationText: "并发新编辑")
        let delta4 = try #require(TaskDocumentDelta.diff(from: after3, to: after4))
        try TaskJournal.appendEncodedDelta(try TaskJournal.encodeDeltaLine(delta4, seq: 5),
                                           baseDigest: baseDigest, to: journalURL)

        let recovered1 = try TaskJournal.recover(snapshotURL: snapshotURL, journalURL: journalURL)
        #expect(recovered1.task == after4 && recovered1.entryCount == 1 && recovered1.hasPendingEntries)
        // Reopening again after rotation remains idempotent.
        let recovered2 = try TaskJournal.recover(snapshotURL: snapshotURL, journalURL: journalURL)
        #expect(recovered2.task == after4 && recovered2.entryCount == 1 && recovered2.hasPendingEntries)
    }

    @Test func externalSnapshotOverwriteIsFlaggedAsConflictInsteadOfBlindlyReplaying() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let base = try makeTask()
        let snapshotURL = root.appendingPathComponent("\(base.id.uuidString).voxline")
        let journalURL = root.appendingPathComponent(".journals/\(base.id.uuidString).journal")
        let baseData = try TaskDocumentCodec.encode(base)
        try baseData.write(to: snapshotURL, options: .atomic)
        let baseDigest = TaskJournal.digest(of: baseData)

        var edited = base
        let orig = edited.items[0].cues[0]
        try edited.items[0].editSubtitle(comparedTo: orig, sourceText: orig.sourceText, translationText: "本地编辑")
        let delta = try #require(TaskDocumentDelta.diff(from: base, to: edited))
        try TaskJournal.appendEncodedDelta(try TaskJournal.encodeDeltaLine(delta, seq: 1),
                                           baseDigest: baseDigest, to: journalURL)

        var foreign = base
        foreign.title = "External Overwrite"
        try TaskDocumentCodec.encode(foreign).write(to: snapshotURL, options: .atomic)

        let recovered = try TaskJournal.recover(snapshotURL: snapshotURL, journalURL: journalURL)
        #expect(recovered.isConflict && recovered.task == foreign)
        #expect(FileManager.default.fileExists(atPath: journalURL.path))
    }

    @Test func proofreadingUpdateItemCoalescesSyncPublishAndFlushesExplicitly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud/Tasks")
        let recovery = root.appendingPathComponent("recovery")

        let docs = try await SharedTaskDocuments.open(directory: cloud, recoveryDirectory: recovery)
        let library = TaskLibrary(tasksDirectory: local, sharedPublicationInterval: .seconds(60),
                                  editPublicationInterval: .seconds(10), compactionInterval: .seconds(10))
        try await library.connectSharedDocumentsAsync(docs)
        let initial = try makeTask()
        try library.save(initial)
        try await library.publishSharedCheckpointsAsync()
        let cloudURL = try #require(library.url(for: initial.id))

        for i in 0..<3 {
            let current = try #require(library.task(for: initial.id)).items[0]
            var updated = current
            try updated.editSubtitle(comparedTo: current.cues[i], sourceText: current.cues[i].sourceText, translationText: "校对 \(i)")
            try library.updateItem(updated, taskID: initial.id, comparedTo: current)
        }
        // Still coalesced within the 10 s edit publish window, yet durable in recovery delta journal across restarts.
        #expect(docs.pendingURLs == [cloudURL.standardizedFileURL])
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: cloudURL)) == initial)

        let restarted = try await SharedTaskDocuments.open(directory: cloud, recoveryDirectory: recovery)
        let restored = try await restarted.readTaskAsync(cloudURL, recordSnapshot: false)
        #expect(restored.items[0].cues[2].translation == .succeeded(text: "校对 2", sourceRevision: 1))

        // Explicit flushAndPublish publishes immediately.
        try await library.flushAndPublish(taskID: initial.id)
        #expect(docs.pendingURLs.isEmpty)
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: cloudURL)).items[0].cues[2].translation == .succeeded(text: "校对 2", sourceRevision: 1))
    }
}
