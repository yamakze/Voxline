import Foundation
import Testing
@testable import VoxlineCore
@testable import VoxlineMedia
@testable import VoxlineTranslation
@testable import VoxlineWorkflow

private struct NoopTranscriptionPipeline: MediaTranscriptionPipeline {
    func extractBatches(item: TaskMediaItem, progress: @escaping @Sendable (AudioExtractionProgress) -> Void,
                        yield: @escaping @Sendable ([TranscriptionAudio]) async throws -> Void) async throws {}
    func transcribe(mediaID: UUID, audio: TranscriptionAudio, settings: TranscriptionSettings, context: TranscriptionRunContext,
                    progress: @escaping @Sendable (TranscriptionProgress) -> Void) async throws -> TranscriptionEvidence {
        throw CocoaError(.userCancelled)
    }
}

private struct StubTranslationPipeline: SubtitleTranslationPipeline {
    func translate(settings: TranslationSettings, request: SubtitleTranslationRequest) async throws -> [TranslationBatchOutput] {
        request.inputs.map { TranslationBatchOutput(cueID: $0.cueID, text: "已译:\($0.sourceText)") }
    }
}

@Suite("Local storage inventory and safe cleanup invariants", .serialized)
@MainActor
struct LocalStorageManagerTests {
    @MainActor
    private struct Fixture {
        let root: URL
        let tasksDir: URL
        let supportDir: URL
        let cachesDir: URL
        let managed: ManagedMediaStore
        let mediaStore: LocalMediaStore
        let library: TaskLibrary
        let queue: TaskProcessingQueue
        let manager: LocalStorageManager

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("voxline-storage-\(UUID())", isDirectory: true)
            tasksDir = root.appendingPathComponent("Tasks", isDirectory: true)
            supportDir = root.appendingPathComponent("Support", isDirectory: true)
            cachesDir = root.appendingPathComponent("Caches", isDirectory: true)
            try FileManager.default.createDirectory(at: tasksDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
            managed = ManagedMediaStore(applicationSupport: supportDir)
            mediaStore = LocalMediaStore(directory: supportDir.appending(path: LocalMediaStore.directoryPath), managedMedia: managed)
            library = TaskLibrary(tasksDirectory: tasksDir, resourceCleanup: .init(applicationSupport: supportDir, caches: cachesDir))
            queue = TaskProcessingQueue(library: library, pipeline: NoopTranscriptionPipeline(), translationPipeline: StubTranslationPipeline())
            manager = LocalStorageManager(library: library, queue: queue, applicationSupport: supportDir, caches: cachesDir, managedMedia: managed)
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }

        func makeManagedFile(name: String, bytes: Int, fingerprint: String) throws -> (container: URL, file: URL, identity: MediaIdentity) {
            let container = try managed.createLeasedContainer().url
            let file = container.appendingPathComponent(name)
            try Data(repeating: 0x42, count: bytes).write(to: file)
            let identity = try MediaIdentity(fileName: name, byteCount: Int64(bytes),
                                             fingerprint: fingerprint, durationMilliseconds: 5_000, audioTrackID: 1)
            return (container, file, identity)
        }

        func makeSettledTask(title: String, identity: MediaIdentity,
                             translationSettings: TranslationSettings? = nil) throws -> (ProcessingTask, TaskMediaItem) {
            var item = TaskMediaItem(title: title, kind: .video, source: .localFile(fileName: identity.fileName))
            try item.associateMedia(identity)
            let entries = [
                SubtitleImportEntry(startMilliseconds: 0, endMilliseconds: 2_000, text: "First line"),
                SubtitleImportEntry(startMilliseconds: 2_000, endMilliseconds: 4_000, text: "Second line")
            ]
            var task = ProcessingTask(title: title, items: [item],
                                      parameters: TaskParameters(transcription: .whisperKitBaseline, translation: translationSettings))
            try task.recordStart()
            try task.importOriginalSubtitles(mediaID: item.id, entries: entries,
                                             origin: .file(name: "sub.srt"), comparedTo: item)
            var updated = task.items[0]
            if let first = updated.cues.first {
                try updated.editSubtitle(comparedTo: first, sourceText: first.sourceText, translationText: "第一句")
            }
            if translationSettings == nil { updated.status = .completed }
            task.items[0] = updated
            return (task, updated)
        }
    }

    @Test func cancelledInventoryDoesNotPublishAPartialScan() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let scan = Task { try await fixture.manager.scan() }
        scan.cancel()
        await #expect(throws: CancellationError.self) { try await scan.value }
    }

    @Test func onlyScopedBookmarksAffectManagedCleanupAndCachesDependOnTasks() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let (container, file, identity) = try fixture.makeManagedFile(
            name: "download.mp4", bytes: 4096, fingerprint: String(repeating: "c", count: 64)
        )
        let id = UUID()
        let directory = fixture.supportDir.appending(path: LocalMediaStore.directoryPath)
        try await fixture.mediaStore.save(mediaID: id, identity: identity, url: file)
        let scoped = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let unscoped = directory.appending(path: "\(id).json")
        try Data("{}".utf8).write(to: unscoped)
        let cache = fixture.cachesDir.appending(path: "\(AudioExtractor.directoryPath)/\(id)")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: scoped)

        let blocked = try await fixture.manager.scan()
        #expect(!blocked.hasUndownloadedCloudTask)
        #expect(blocked.warnings.count == 1)
        #expect(blocked.managedMedia.first?.protectionReason == .incompleteScan)
        let cleared = try await fixture.manager.clearProcessingCaches(selectedIDs: [.init(kind: .audioExtraction, mediaID: id)])
        #expect(cleared.removedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: cache.path))

        try await fixture.mediaStore.save(mediaID: id, identity: identity, url: file)
        let inventory = try await fixture.manager.scan()
        #expect(inventory.warnings.isEmpty)
        #expect(inventory.unusedManagedMedia.count == 1)
        let outcome = try await fixture.manager.cleanUnusedFiles(managedContainers: [container], caches: [], associations: [])
        #expect(outcome.removedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: unscoped.path))
    }

    #if os(macOS)
    @Test func missingExternalBookmarkDoesNotBlockUnrelatedManagedRemoval() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let (container, file, identity) = try fixture.makeManagedFile(
            name: "download.mp4", bytes: 4096, fingerprint: String(repeating: "d", count: 64))
        let (task, item) = try fixture.makeSettledTask(title: "Download", identity: identity)
        try fixture.library.save(task)
        try await fixture.mediaStore.save(mediaID: item.id, identity: identity, url: file)

        let directory = fixture.supportDir.appending(path: LocalMediaStore.directoryPath)
        let external = fixture.root.appending(path: "external.mov")
        try Data([1]).write(to: external)
        let id = UUID()
        let media = try MediaIdentity(fileName: external.lastPathComponent, byteCount: 1,
            fingerprint: String(repeating: "e", count: 64), durationMilliseconds: 1_000, audioTrackID: 2)
        try await fixture.mediaStore.save(mediaID: id, identity: media, url: external)
        let record = directory.appending(path: "\(id)-\(media.fingerprint)-2.json")
        // A bookmark without an app scope reproduces Cocoa 259 even when the file is gone.
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
        json["bookmark"] = try external.bookmarkData(options: .minimalBookmark).base64EncodedString()
        try JSONSerialization.data(withJSONObject: json).write(to: record)
        let blocked = try await fixture.manager.scan()
        #expect(blocked.managedMedia.first?.protectionReason == .incompleteScan)
        #expect(blocked.warnings.first?.contains(media.fileName) == true)
        try FileManager.default.removeItem(at: external)

        let inventory = try await fixture.manager.scan()
        #expect(inventory.warnings.isEmpty)
        #expect(inventory.isReferenceGraphComplete)
        let stale = try #require(inventory.orphanedAssociations.first)
        #expect(stale.isMissingFile && stale.fileName == media.fileName)
        let removal = try await fixture.manager.removeManagedMedia(expectedTaskIDsByContainer: [container: [task.id]])
        #expect(removal.removedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: record.path))
        let cleanup = try await fixture.manager.cleanUnusedFiles(managedContainers: [], caches: [], associations: [stale.id])
        #expect(cleanup.removedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: record.path))
        #expect(fixture.library.task(for: task.id) == task)
    }
    #endif

    @Test func modelSizeIncludesCompiledCoreMLPackageWeights() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let weights = fixture.supportDir.appending(path: "Voxline/Models/AudioEncoder.mlmodelc/weights/weight.bin")
        try FileManager.default.createDirectory(at: weights.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 42, count: 65536).write(to: weights)
        let allocated = try #require(weights.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize)
        #expect(allocated > 0)
        let inventory = try await fixture.manager.scan()
        #expect(inventory.modelBytes == Int64(allocated))
    }

    @Test func sharedManagedFileCountedOnceAndRefusesRemovalWhenNewReferenceAppears() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        let fp = String(repeating: "a", count: 64)
        let (container, file, identity) = try fixture.makeManagedFile(name: "shared.mp4", bytes: 4096, fingerprint: fp)

        let (task1, item1) = try fixture.makeSettledTask(title: "Task 1", identity: identity)
        let (task2, item2) = try fixture.makeSettledTask(title: "Task 2", identity: identity)
        try fixture.library.save(task1)
        try fixture.library.save(task2)
        try await fixture.mediaStore.save(mediaID: item1.id, identity: identity, url: file)
        try await fixture.mediaStore.save(mediaID: item2.id, identity: identity, url: file)

        let inventory = try await fixture.manager.scan()
        #expect(inventory.isReferenceGraphComplete)
        #expect(inventory.managedMedia.count == 1)
        let entry = try #require(inventory.managedMedia.first)
        #expect(entry.references.count == 2)
        #expect(entry.referencedTaskIDs == Set([task1.id, task2.id]))
        // Shared file counted only once in total managed bytes.
        #expect(inventory.managedMediaBytes == entry.byteCount)

        // Confirming only task1 (simulating task2 added after scan) must refuse deletion.
        let skipped = try await fixture.manager.removeManagedMedia(expectedTaskIDsByContainer: [container: [task1.id]])
        #expect(skipped.removedCount == 0)
        #expect(skipped.hasSkips)
        #expect(FileManager.default.fileExists(atPath: file.path))

        // Confirming both tasks removes the managed copy while preserving both tasks' subtitles and checkpoints.
        let removed = try await fixture.manager.removeManagedMedia(expectedTaskIDsByContainer: [container: [task1.id, task2.id]])
        #expect(removed.removedCount == 1)
        #expect(removed.reclaimedBytes == entry.byteCount)
        #expect(!FileManager.default.fileExists(atPath: container.path))
        #expect(fixture.library.task(for: task1.id)?.items[0].cues == item1.cues)
        #expect(fixture.library.task(for: task2.id)?.items[0].cues == item2.cues)
        #expect(fixture.library.task(for: task1.id)?.items[0].media == identity)
    }

    @Test func activeLeaseUnfinishedTaskAndUndownloadedCloudTaskBlockUnsafeCleanup() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        // 1. Unbookmarked container with active lease (e.g. downloading / draft import) is NOT unused.
        let (leasedContainer, leasedFile, _) = try fixture.makeManagedFile(name: "downloading.mp4", bytes: 2048,
                                                                           fingerprint: String(repeating: "b", count: 64))
        let lease = try #require(fixture.managed.acquireLease(for: leasedFile))
        defer { lease.release() }

        // 2. Unfinished transcription item still relies on its managed original.
        let unfinishedFP = String(repeating: "c", count: 64)
        let (unfinishedContainer, unfinishedFile, unfinishedID) = try fixture.makeManagedFile(name: "pending.mp4", bytes: 2048, fingerprint: unfinishedFP)
        var unfinishedItem = TaskMediaItem(title: "Pending", kind: .video, source: .localFile(fileName: "pending.mp4"))
        try unfinishedItem.associateMedia(unfinishedID)
        let unfinishedTask = ProcessingTask(title: "Unfinished", items: [unfinishedItem])
        try fixture.library.save(unfinishedTask)
        try await fixture.mediaStore.save(mediaID: unfinishedItem.id, identity: unfinishedID, url: unfinishedFile)

        // 3. Truly unused container.
        let (orphanContainer, _, _) = try fixture.makeManagedFile(name: "orphan.mp4", bytes: 1024,
                                                                  fingerprint: String(repeating: "d", count: 64))

        let inv1 = try await fixture.manager.scan()
        #expect(inv1.isReferenceGraphComplete)
        let leasedEntry = try #require(inv1.managedMedia.first { $0.containerURL.standardizedFileURL == leasedContainer.standardizedFileURL })
        #expect(leasedEntry.protectionReason == .inUse)
        #expect(!leasedEntry.isUnused)

        let unfinishedEntry = try #require(inv1.managedMedia.first { $0.containerURL.standardizedFileURL == unfinishedContainer.standardizedFileURL })
        #expect(unfinishedEntry.protectionReason == .incompleteTranscription)

        #expect(inv1.unusedManagedMedia.map(\.containerURL.standardizedFileURL) == [orphanContainer.standardizedFileURL])

        // 4. Undownloaded iCloud task placeholder disables unused file listing & cleanup completely.
        let sharedDir = fixture.root.appendingPathComponent("Shared", isDirectory: true)
        let recoveryDir = fixture.root.appendingPathComponent("Recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)
        let sharedPlaceholder = sharedDir.appendingPathComponent(".\(UUID().uuidString).voxline.icloud")
        try Data("stub".utf8).write(to: sharedPlaceholder)
        let sharedDocs = try await SharedTaskDocuments.open(directory: sharedDir, recoveryDirectory: recoveryDir)
        try await fixture.library.connectSharedDocumentsAsync(sharedDocs)

        let invWithCloud = try await fixture.manager.scan()
        #expect(invWithCloud.hasUndownloadedCloudTask)
        #expect(!invWithCloud.isReferenceGraphComplete)
        #expect(invWithCloud.unusedManagedMedia.isEmpty)

        let blocked = try await fixture.manager.cleanUnusedFiles(managedContainers: [orphanContainer], caches: [], associations: [])
        #expect(blocked.removedCount == 0)
        #expect(FileManager.default.fileExists(atPath: orphanContainer.path))
    }

    @Test func threeCleanupActionsAreIndependentAndNoMediaTaskCanExportAndFinishTranslation() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        let fp = String(repeating: "e", count: 64)
        let (container, file, identity) = try fixture.makeManagedFile(name: "episode.mp4", bytes: 4096, fingerprint: fp)
        let translationSettings = try TranslationSettings(
            baseURL: URL(string: "https://api.example.com/v1")!, modelID: "gpt-4o-mini",
            targetLanguage: "zh-Hans", serviceID: UUID()
        )
        let (task, item) = try fixture.makeSettledTask(title: "Podcast", identity: identity, translationSettings: translationSettings)
        try fixture.library.save(task)
        try await fixture.mediaStore.save(mediaID: item.id, identity: identity, url: file)

        // Create audio extraction cache + transcription cache for this item, plus an orphaned cache and external untouched file.
        let audioCache = fixture.cachesDir.appendingPathComponent("\(AudioExtractor.directoryPath)/\(item.id.uuidString)/chunk.pcm")
        let transCache = fixture.cachesDir.appendingPathComponent("\(TranscriptionEvidenceCodec.directoryPath)/\(item.id.uuidString)/ev.json")
        let orphanCacheID = UUID()
        let orphanCache = fixture.cachesDir.appendingPathComponent("\(AudioExtractor.directoryPath)/\(orphanCacheID.uuidString)/old.pcm")
        let externalFile = fixture.root.appendingPathComponent("user-export.mp4")
        for url in [audioCache, transCache, orphanCache, externalFile] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0x11, count: 512).write(to: url)
        }

        // Action 1: Clear only audio extraction cache -> preserves managed media, bookmarks, transcription cache, task.
        let inv1 = try await fixture.manager.scan()
        let audioID = ProcessingCacheEntry.ID(kind: .audioExtraction, mediaID: item.id)
        let cacheOutcome = try await fixture.manager.clearProcessingCaches(selectedIDs: [audioID])
        #expect(cacheOutcome.removedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: audioCache.path))
        #expect(FileManager.default.fileExists(atPath: transCache.path))
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(try await fixture.mediaStore.resolve(mediaID: item.id, identity: identity) != nil)

        // Action 2: Remove managed media (alsoClearCaches = false) -> preserves transcription cache, task, subtitles, checkpoints.
        let mediaOutcome = try await fixture.manager.removeManagedMedia(expectedTaskIDsByContainer: [container: [task.id]], alsoClearCaches: false)
        #expect(mediaOutcome.removedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: container.path))
        #expect(FileManager.default.fileExists(atPath: transCache.path))
        #expect(try await fixture.mediaStore.resolve(mediaID: item.id, identity: identity) == nil)

        // Without local media: task still loads intact, source SRT export succeeds, and remaining untranslated cue translates cleanly.
        let reopened = try #require(fixture.library.task(for: task.id))
        #expect(reopened.items[0].cues == item.cues)
        #expect(reopened.items[0].checkpoint == item.checkpoint)
        let sourceSRT = try SubtitleExporter.generateSRT(cues: reopened.items[0].cues, kind: .source)
        #expect(sourceSRT.contains("First line") && sourceSRT.contains("Second line"))

        try fixture.queue.start(taskID: task.id)
        await fixture.queue.waitUntilIdle()
        let translated = try #require(fixture.library.task(for: task.id)?.items[0])
        #expect(translated.status == .completed)
        if case .succeeded(let firstTrans, _) = translated.cues[0].translation {
            #expect(firstTrans == "第一句") // Manual translation preserved
        } else {
            Issue.record("Expected preserved first translation")
        }
        if case .succeeded(let secondTrans, _) = translated.cues[1].translation {
            #expect(secondTrans == "已译:Second line") // Only remaining line translated
        } else {
            Issue.record("Expected translated second cue")
        }
        let bilingualSRT = try SubtitleExporter.generateSRT(cues: translated.cues, kind: .bilingual)
        #expect(bilingualSRT.contains("第一句") && bilingualSRT.contains("已译:Second line"))

        // Action 3: Clean unused files (orphan cache) and verify idempotent repeat cleanup.
        let orphanEntryID = ProcessingCacheEntry.ID(kind: .audioExtraction, mediaID: orphanCacheID)
        let unusedOutcome = try await fixture.manager.cleanUnusedFiles(managedContainers: [], caches: [orphanEntryID], associations: [])
        #expect(unusedOutcome.removedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: orphanCache.path))

        let repeatOutcome = try await fixture.manager.cleanUnusedFiles(managedContainers: [], caches: [orphanEntryID], associations: [])
        #expect(repeatOutcome.removedCount == 0)
        #expect(repeatOutcome.reclaimedBytes == 0)

        // External file untouched throughout.
        #expect(FileManager.default.fileExists(atPath: externalFile.path))
        #expect(inv1.managedMediaBytes > 0)
    }

    @Test func activeTaskBlocksCleanupButDiagnosticCopiesAreIndependent() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        let fp = String(repeating: "f", count: 64)
        let (container, file, identity) = try fixture.makeManagedFile(name: "active.mp4", bytes: 1024, fingerprint: fp)
        let (task, settledItem) = try fixture.makeSettledTask(title: "Running", identity: identity)
        try fixture.library.save(task)
        try await fixture.mediaStore.save(mediaID: settledItem.id, identity: identity, url: file)
        fixture.library.protectedTaskID = task.id

        let inv = try await fixture.manager.scan()
        let entry = try #require(inv.managedMedia.first)
        #expect(entry.protectionReason == .queuedOrRunning)
        let blocked = try await fixture.manager.removeManagedMedia(expectedTaskIDsByContainer: [container: [task.id]])
        #expect(blocked.removedCount == 0)
        #expect(FileManager.default.fileExists(atPath: file.path))

        // Recovery evidence is persisted in the checkpoint, independently of diagnostic files.
        fixture.library.protectedTaskID = nil
        var recoveryItem = TaskMediaItem(title: "Recoverable", kind: .audio, source: .localFile(fileName: "rec.m4a"))
        let recID = try MediaIdentity(fileName: "rec.m4a", byteCount: 512, fingerprint: String(repeating: "9", count: 64),
                                      durationMilliseconds: 10_000, audioTrackID: 1)
        try recoveryItem.associateMedia(recID)
        let params = TaskParameters(transcription: .whisperKitBaseline, translation: nil)
        var recTask = ProcessingTask(title: "RecoveryTask", items: [recoveryItem], parameters: params)
        try recTask.recordStart()
        let chunks = try recTask.items[0].planExtractedAudio(
            parameters: params,
            ranges: [TranscriptionChunkRange(sourceStartMilliseconds: 0, durationMilliseconds: 5_000)],
            through: 5_000
        )
        let srcID = try recTask.items[0].beginTranscriptionChunk(chunks[0].id)
        let audio = try TranscriptionAudio(localURL: fixture.root.appendingPathComponent("chunk.pcm"),
                                           sourceStartMilliseconds: 0, durationMilliseconds: 5_000)
        var evidence = TranscriptionEvidence(settings: .whisperKitBaseline, audio: audio)
        evidence.failureReason = "timeout"
        try recTask.items[0].recordTranscriptionFailure(chunks[0].id, sourceID: srcID, reason: "timeout", evidence: evidence)
        try fixture.library.save(recTask)

        let recCacheFile = fixture.cachesDir.appendingPathComponent("\(TranscriptionEvidenceCodec.directoryPath)/\(recoveryItem.id.uuidString)/ev.json")
        try FileManager.default.createDirectory(at: recCacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: recCacheFile)

        let inv2 = try await fixture.manager.scan()
        let recCacheID = ProcessingCacheEntry.ID(kind: .transcription, mediaID: recoveryItem.id)
        let recEntry = try #require(inv2.processingCaches.first { $0.id == recCacheID })
        #expect(recEntry.isRemovable)
        fixture.library.protectedTaskID = recTask.id
        let blockedCache = try await fixture.manager.clearProcessingCaches(selectedIDs: [recCacheID])
        #expect(blockedCache.removedCount == 0)
        #expect(FileManager.default.fileExists(atPath: recCacheFile.path))
        fixture.library.protectedTaskID = nil
        let cleared = try await fixture.manager.clearProcessingCaches(selectedIDs: [recCacheID])
        #expect(cleared.removedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: recCacheFile.path))
        let reopened = TaskLibrary(tasksDirectory: fixture.tasksDir)
        #expect(reopened.task(for: recTask.id)?.items.first?.checkpoint == recTask.items[0].checkpoint)
    }

    @Test func unfinishedCopyStillProtectsMediaWhenItsReferenceIsAlreadyListed() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let (_, file, identity) = try fixture.makeManagedFile(name: "pending.mp4", bytes: 2048,
                                                               fingerprint: String(repeating: "a", count: 64))
        let (completed, item) = try fixture.makeSettledTask(title: "Video", identity: identity)
        var pending = completed
        try pending.useSpeechRecognition(mediaID: item.id, comparedTo: item)
        try fixture.library.save(pending)
        fixture.library.register(completed, at: fixture.library.defaultURL(for: completed.id))
        try await fixture.mediaStore.save(mediaID: item.id, identity: identity, url: file)

        let inventory = try await fixture.manager.scan()
        let entry = try #require(inventory.managedMedia.first)
        #expect(entry.references.count == 1)
        #expect(entry.protectionReason == .incompleteTranscription)
    }

    @Test func mergesReferencesAcrossMultipleDocumentVersionsOfSameTaskIDAndDefaultInitSharesLeases() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        // Default production initializer shares ManagedMediaStore.shared lease registry.
        let defaultManager = LocalStorageManager(library: fixture.library)
        let dummyContainer = ManagedMediaStore.shared.rootURL.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let lease = try #require(ManagedMediaStore.shared.acquireLease(for: dummyContainer))
        #expect(defaultManager.managedMedia.isContainerActive(dummyContainer))
        lease.release()
        #expect(!defaultManager.managedMedia.isContainerActive(dummyContainer))

        // Two readable copies with the same task.id referencing different media items:
        // neither copy's media or cache may be classified as unused.
        let fpDisk = String(repeating: "7", count: 64)
        let fpMem = String(repeating: "8", count: 64)
        let (containerDisk, fileDisk, idDisk) = try fixture.makeManagedFile(name: "disk-version.mp4", bytes: 2048, fingerprint: fpDisk)
        let (containerMem, fileMem, idMem) = try fixture.makeManagedFile(name: "mem-version.mp4", bytes: 2048, fingerprint: fpMem)

        let (baseTask, diskItem) = try fixture.makeSettledTask(title: "Versioned", identity: idDisk)
        try fixture.library.save(baseTask)
        // Write a separate recent copy with the SAME task.id holding diskItem, while library in-memory replaces it with memItem.
        let recentCopyURL = fixture.root.appendingPathComponent("recent-copy.voxline")
        try TaskDocumentCodec.encode(baseTask).write(to: recentCopyURL)

        let (_, memItem) = try fixture.makeSettledTask(title: "Versioned", identity: idMem)
        var inMemoryVersion = baseTask
        inMemoryVersion.items = [memItem]

        let multiLibrary = TaskLibrary(
            tasksDirectory: fixture.tasksDir,
            recentDocumentURLs: { [recentCopyURL] },
            resourceCleanup: .init(applicationSupport: fixture.supportDir, caches: fixture.cachesDir)
        )
        multiLibrary.register(inMemoryVersion, at: multiLibrary.defaultURL(for: inMemoryVersion.id))
        try await fixture.mediaStore.save(mediaID: diskItem.id, identity: idDisk, url: fileDisk)
        try await fixture.mediaStore.save(mediaID: memItem.id, identity: idMem, url: fileMem)

        let multiManager = LocalStorageManager(
            library: multiLibrary, applicationSupport: fixture.supportDir,
            caches: fixture.cachesDir, managedMedia: fixture.managed
        )
        let inventory = try await multiManager.scan()
        #expect(inventory.isReferenceGraphComplete)
        let diskEntry = try #require(inventory.managedMedia.first { $0.containerURL.standardizedFileURL == containerDisk.standardizedFileURL })
        let memEntry = try #require(inventory.managedMedia.first { $0.containerURL.standardizedFileURL == containerMem.standardizedFileURL })
        #expect(!diskEntry.isUnused)
        #expect(!memEntry.isUnused)
        #expect(diskEntry.references.count == 1)
        #expect(memEntry.references.count == 1)
    }
}
