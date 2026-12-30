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
            let start = Int64(i) * 1000
            return SubtitleImportEntry(startMilliseconds: start, endMilliseconds: start + 1000, text: "Line \(i)")
        }
        try task.importOriginalSubtitles(mediaID: item.id, entries: entries, origin: .file(name: "clip.srt"), comparedTo: item)
        for i in task.items[0].cues.indices {
            task.items[0].cues[i].translation = .succeeded(text: "初始 \(i)", sourceRevision: 1)
        }
        task.items[0].status = .completed
        return task
    }

    private func makeRichCheckpointTask() throws -> ProcessingTask {
        let media = try MediaIdentity(fileName: "long.mp4", byteCount: 1024,
            fingerprint: String(repeating: "b", count: 64), durationMilliseconds: 3_000_000, audioTrackID: 1)
        let settings = try TranslationSettings(baseURL: URL(string: "https://api.example/v1")!,
            modelID: "model", targetLanguage: "zh-Hans", serviceID: UUID(), batchSize: 10)
        let ranges = (0..<100).map {
            TranscriptionChunkRange(sourceStartMilliseconds: Int64($0 * 30_000), durationMilliseconds: 30_000)
        }
        let item = TaskMediaItem(title: "Long", kind: .video, source: .associated(media))
        var task = ProcessingTask(title: "Rich Checkpoint Task", items: [item],
            parameters: .init(transcription: .whisperKitBaseline, translation: settings))
        try task.recordStart()
        try task.items[0].initializeCheckpoint(parameters: task.parameters, ranges: ranges)
        let dummyAudioURL = FileManager.default.temporaryDirectory.appendingPathComponent("chunk.wav")
        for chunk in try #require(task.items[0].checkpoint?.chunks) {
            let sourceID = try task.items[0].beginTranscriptionChunk(chunk.id)
            let audio = try TranscriptionAudio(localURL: dummyAudioURL, sourceStartMilliseconds: chunk.range.sourceStartMilliseconds,
                                               durationMilliseconds: chunk.range.durationMilliseconds)
            var evidence = TranscriptionEvidence(settings: task.parameters.transcription, audio: audio)
            evidence.outcome = .completed
            let baseSec = Double(chunk.range.sourceStartMilliseconds) / 1000
            evidence.segments = (0..<5).map { s in
                RawTranscriptionSegment(startSeconds: baseSec + Double(s * 5), endSeconds: baseSec + Double(s * 5 + 4),
                                        text: "Segment \(chunk.range.sourceStartMilliseconds) line \(s)", words: nil)
            }
            let segmented = try SubtitleSegmenter.segment(evidence, sourceID: sourceID,
                                                          mediaDurationMilliseconds: media.durationMilliseconds)
            try task.items[0].commitTranscriptionChunk(chunk.id, result: segmented)
        }
        _ = try task.items[0].prepareTranslationBatches { plan in
            stride(from: 0, to: plan.untranslatedCueIDs.count, by: 10).map {
                Array(plan.untranslatedCueIDs[$0..<min($0 + 10, plan.untranslatedCueIDs.count)])
            }
        }
        task.items[0].translationBrief = TranslationBrief(
            synopsis: String(repeating: "Technical lecture context. ", count: 40),
            styleNotes: "Concise natural Chinese subtitles preserving technical identifiers.",
            glossary: (0..<40).map { TranslationGlossaryEntry(source: "Term\($0)", target: "术语\($0)") }
        )
        return task
    }

    @Test func tornTailIsTruncatedOnRecoverySoSubsequentEditsPersistAcrossSecondCrash() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let base = try makeTask()
        let library1 = TaskLibrary(tasksDirectory: root, compactionInterval: .seconds(60))
        try library1.save(base)
        for i in 0..<5 {
            let current = try #require(library1.task(for: base.id)).items[0]
            var edited = current
            try edited.editSubtitle(comparedTo: current.cues[i], sourceText: current.cues[i].sourceText, translationText: "修改 \(i)")
            try library1.updateItem(edited, taskID: base.id, comparedTo: current)
        }
        let journalURL = root.appendingPathComponent(".journals/\(base.id.uuidString).journal")
        var raw = try Data(contentsOf: journalURL)
        raw.removeLast(25)
        try raw.write(to: journalURL)

        // First recovery drops the torn 5th edit and repairs the tail on disk.
        let library2 = TaskLibrary(tasksDirectory: root, compactionInterval: .seconds(60))
        let afterFirstRecovery = try #require(library2.task(for: base.id))
        #expect(afterFirstRecovery.items[0].cues[3].translation == .succeeded(text: "修改 3", sourceRevision: 1))
        #expect(afterFirstRecovery.items[0].cues[4].translation == .succeeded(text: "初始 4", sourceRevision: 1))

        // Continue editing BEFORE compaction, then simulate another crash before flush.
        for i in 4..<6 {
            let current = try #require(library2.task(for: base.id)).items[0]
            var edited = current
            try edited.editSubtitle(comparedTo: current.cues[i], sourceText: current.cues[i].sourceText, translationText: "恢复后修改 \(i)")
            try library2.updateItem(edited, taskID: base.id, comparedTo: current)
        }

        let library3 = TaskLibrary(tasksDirectory: root, compactionInterval: .seconds(60))
        let afterSecondRecovery = try #require(library3.task(for: base.id))
        #expect(afterSecondRecovery.items[0].cues[3].translation == .succeeded(text: "修改 3", sourceRevision: 1))
        #expect(afterSecondRecovery.items[0].cues[4].translation == .succeeded(text: "恢复后修改 4", sourceRevision: 1))
        #expect(afterSecondRecovery.items[0].cues[5].translation == .succeeded(text: "恢复后修改 5", sourceRevision: 1))
    }

    @Test func tornPageWithNewlineRecoversButVerifiedUndecodableRecordIsPreserved() throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = TaskLibrary(tasksDirectory: root, compactionInterval: .seconds(60))
        let task = try makeTask()
        try library.save(task)
        try library.commitCheckpoint(taskID: task.id) { $0.title = "Saved" }
        let snapshot = library.defaultURL(for: task.id)
        let journal = try #require(TaskJournalStore.journalURL(for: snapshot, tasksDirectory: root))
        let valid = try Data(contentsOf: journal)
        var torn = valid
        torn.append(Data(repeating: 0, count: 4096))
        torn.append(0x0A)
        try torn.write(to: journal)
        #expect(try TaskJournal.recover(snapshotURL: snapshot, journalURL: journal).task.title == "Saved")
        #expect(try Data(contentsOf: journal) == valid)

        let payload = Data("{}".utf8)
        let unknown = valid + Data("\(TaskJournal.digest(of: payload).prefix(16)):{}\n".utf8)
        try unknown.write(to: journal)
        #expect(throws: DecodingError.self) {
            try TaskJournal.recover(snapshotURL: snapshot, journalURL: journal)
        }
        #expect(try Data(contentsOf: journal) == unknown)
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

        // Crash after writing commit marker but BEFORE atomic snapshot swap.
        let (staged, targetDigest) = try TaskJournal.stageSnapshot(after5, alongside: snapshotURL)
        try TaskJournal.appendCommitMarker(targetDigest: targetDigest, compactedSeq: 5, seq: 6, to: journalURL)
        let beforeSwap = try TaskJournal.recover(snapshotURL: snapshotURL, journalURL: journalURL)
        #expect(beforeSwap.task == after5 && beforeSwap.hasPendingEntries && beforeSwap.entryCount == 5)

        // Crash AFTER atomic snapshot swap, BEFORE journal cleanup.
        #expect(rename(staged.path, snapshotURL.path) == 0)
        #expect(FileManager.default.fileExists(atPath: journalURL.path))
        let afterSwap = try TaskJournal.recover(snapshotURL: snapshotURL, journalURL: journalURL)
        #expect(afterSwap.task == after5 && !afterSwap.hasPendingEntries)
        #expect(!FileManager.default.fileExists(atPath: journalURL.path))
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
        let recovered2 = try TaskJournal.recover(snapshotURL: snapshotURL, journalURL: journalURL)
        #expect(recovered2.task == after4 && recovered2.entryCount == 1 && recovered2.hasPendingEntries)
    }

    @Test func externalSnapshotOverwriteThrowsConflictAndPreservesBothFilesInLibrary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let base = try makeTask()
        let library = TaskLibrary(tasksDirectory: root, compactionInterval: .seconds(60))
        try library.save(base)
        let current = try #require(library.task(for: base.id)).items[0]
        var edited = current
        try edited.editSubtitle(comparedTo: current.cues[0], sourceText: current.cues[0].sourceText, translationText: "本地编辑")
        try library.updateItem(edited, taskID: base.id, comparedTo: current)

        let snapshotURL = library.defaultURL(for: base.id)
        let journalURL = root.appendingPathComponent(".journals/\(base.id.uuidString).journal")
        #expect(FileManager.default.fileExists(atPath: journalURL.path))

        var foreign = base
        foreign.title = "External Overwrite"
        try TaskDocumentCodec.encode(foreign).write(to: snapshotURL, options: .atomic)

        let editedTask = try #require(library.task(for: base.id))
        let journalBefore = try Data(contentsOf: journalURL)
        await #expect(throws: TaskJournalError.snapshotConflict) {
            try await library.flushPendingWrites(taskID: base.id)
        }
        #expect(throws: TaskJournalError.snapshotConflict) { try library.save(editedTask) }
        #expect(try Data(contentsOf: journalURL) == journalBefore)
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: snapshotURL)) == foreign)
        #expect(throws: TaskJournalError.snapshotConflict) {
            _ = try TaskJournal.recover(snapshotURL: snapshotURL, journalURL: journalURL)
        }
        // TaskLibrary surfaces the conflict as an unreadable entry and keeps both snapshot and journal untouched.
        let reopened = TaskLibrary(tasksDirectory: root, compactionInterval: .seconds(60))
        let entry = try #require(reopened.entries.first { $0.url?.standardizedFileURL == snapshotURL.standardizedFileURL })
        #expect(entry.task == nil && entry.failure != nil)
        #expect(FileManager.default.fileExists(atPath: snapshotURL.path))
        #expect(FileManager.default.fileExists(atPath: journalURL.path))
    }

    @Test func refreshKeepsRecoveredEditsUntilCompactionResolvesDiskConflict() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let base = try makeTask()
        let original = TaskLibrary(tasksDirectory: root, compactionInterval: .seconds(60))
        try original.save(base)
        try original.commitCheckpoint(taskID: base.id) { $0.title = "Local" }

        let reopened = TaskLibrary(tasksDirectory: root, compactionInterval: .seconds(60))
        let url = reopened.defaultURL(for: base.id)
        var foreign = base
        foreign.title = "External"
        try TaskDocumentCodec.encode(foreign).write(to: url, options: .atomic)
        await reopened.refresh()
        #expect(reopened.task(for: base.id)?.title == "Local")
        await #expect(throws: TaskJournalError.snapshotConflict) {
            try await reopened.flushPendingWrites()
        }
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: url)) == foreign)
    }

    @Test func fullSnapshotReplacementOverExistingJournalIsCleanAndTwoPhase() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let base = try makeTask()
        let library = TaskLibrary(tasksDirectory: root, compactionInterval: .seconds(60))
        try library.save(base)
        let current = try #require(library.task(for: base.id)).items[0]
        var edited = current
        try edited.editSubtitle(comparedTo: current.cues[0], sourceText: current.cues[0].sourceText, translationText: "增量修改")
        try library.updateItem(edited, taskID: base.id, comparedTo: current)

        let snapshotURL = library.defaultURL(for: base.id)
        let journalURL = root.appendingPathComponent(".journals/\(base.id.uuidString).journal")
        #expect(FileManager.default.fileExists(atPath: journalURL.path))

        // Full snapshot replacement cleanly retires the journal through the unified two-phase helper.
        var replaced = try #require(library.task(for: base.id))
        replaced.title = "Full Replaced"
        try library.save(replaced)
        #expect(!FileManager.default.fileExists(atPath: journalURL.path))
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: snapshotURL)).title == "Full Replaced")

        // Verify crash between replaceSnapshot's rename and journal removal recovers cleanly without false conflict.
        let currentAfter = try #require(library.task(for: base.id)).items[0]
        var edited2 = currentAfter
        try edited2.editSubtitle(comparedTo: currentAfter.cues[1], sourceText: currentAfter.cues[1].sourceText, translationText: "待覆盖")
        try library.updateItem(edited2, taskID: base.id, comparedTo: currentAfter)
        var structural = try #require(library.task(for: base.id))
        structural.items.append(.init(title: "Extra", kind: .audio, source: .unassociated))
        let (staged, targetDigest) = try TaskJournal.stageSnapshot(structural, alongside: snapshotURL)
        try TaskJournal.appendCommitMarker(targetDigest: targetDigest, compactedSeq: .max, seq: 0, to: journalURL)
        #expect(rename(staged.path, snapshotURL.path) == 0)

        let recovered = try TaskJournal.recover(snapshotURL: snapshotURL, journalURL: journalURL)
        #expect(recovered.task == structural && !recovered.hasPendingEntries)
        #expect(!FileManager.default.fileExists(atPath: journalURL.path))
    }

    @Test func singleCueEditOnRichCheckpointWritesMinimalDeltaAndPreservesAllMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let rich = try makeRichCheckpointTask()
        let library = TaskLibrary(tasksDirectory: root, compactionInterval: .seconds(60))
        try library.save(rich)
        let snapshotBytes = try Data(contentsOf: library.defaultURL(for: rich.id)).count
        #expect(snapshotBytes > 50_000)

        let current = try #require(library.task(for: rich.id)).items[0]
        var edited = current
        let targetCue = current.cues[250]
        try edited.editSubtitle(comparedTo: targetCue, sourceText: targetCue.sourceText, translationText: "单句校对")
        try library.updateItem(edited, taskID: rich.id, comparedTo: current)

        let journalURL = root.appendingPathComponent(".journals/\(rich.id.uuidString).journal")
        let journalBytes = try Data(contentsOf: journalURL).count
        // Header + single-cue delta must not re-serialize the 100 chunks, 50 batches, or 40-term brief.
        #expect(journalBytes < 2_048)

        let reopened = TaskLibrary(tasksDirectory: root, compactionInterval: .seconds(60))
        let restored = try #require(reopened.task(for: rich.id))
        #expect(restored.items[0].cues[250].translation == .succeeded(text: "单句校对", sourceRevision: 1))
        #expect(restored.items[0].checkpoint == rich.items[0].checkpoint)
        #expect(restored.items[0].translationBrief == rich.items[0].translationBrief)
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
        #expect(docs.pendingURLs == [cloudURL.standardizedFileURL])
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: cloudURL)) == initial)

        let restarted = try await SharedTaskDocuments.open(directory: cloud, recoveryDirectory: recovery)
        let restored = try await restarted.readTaskAsync(cloudURL, recordSnapshot: false)
        #expect(restored.items[0].cues[2].translation == .succeeded(text: "校对 2", sourceRevision: 1))

        await library.persistPendingChanges(taskID: initial.id)
        #expect(docs.pendingURLs.isEmpty)
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: cloudURL)).items[0].cues[2].translation == .succeeded(text: "校对 2", sourceRevision: 1))
    }
}
