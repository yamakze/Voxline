import AVFoundation
import Foundation
import Observation
import Synchronization
import Testing
import VoxlineCore
import VoxlineMedia
import VoxlineTranslation
@testable import VoxlineWorkflow

private actor LocalTranslation: SubtitleTranslationPipeline {
    let interruptAfterFirst: Bool
    let delayMilliseconds: Int
    nonisolated var supportsConcurrentRequests: Bool { !interruptAfterFirst }
    init(interruptAfterFirst: Bool = false, delayMilliseconds: Int = 0) {
        self.interruptAfterFirst = interruptAfterFirst
        self.delayMilliseconds = delayMilliseconds
    }
    var ids: [UUID] = []
    var first: ContinuousClock.Instant?
    func translate(settings: TranslationSettings, request: SubtitleTranslationRequest) async throws -> [TranslationBatchOutput] {
        if interruptAfterFirst && !ids.isEmpty { throw SubtitleTranslationError.invalidResponse }
        if first == nil { first = .now }
        if delayMilliseconds > 0 { try await Task.sleep(for: .milliseconds(delayMilliseconds)) }
        ids.append(contentsOf: request.inputs.map(\.cueID))
        return request.inputs.map { .init(cueID: $0.cueID, text: "译文 " + $0.sourceText) }
    }
}

extension Benchmark {
    private func waitForCondition(_ ready: @MainActor () -> Bool, observe: @MainActor () -> Void) async {
        while !ready() {
            await withCheckedContinuation { continuation in
                let resumed = Mutex(false)
                withObservationTracking {
                    observe()
                } onChange: {
                    if resumed.withLock({ let was = $0; $0 = true; return !was }) {
                        continuation.resume()
                    }
                }
            }
        }
    }

    private func fileVersionStamp(at url: URL) -> (NSObject, NSObject)? {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        guard let values = try? fresh.resourceValues(forKeys: [.fileResourceIdentifierKey, .generationIdentifierKey]),
              let file = values.fileResourceIdentifier as? NSObject,
              let generation = values.generationIdentifier as? NSObject else { return nil }
        return (file, generation)
    }

    func workflow() async throws {
        let inspection = try await MediaInspector.shared.inspect(media)
        let identity = try inspection.identity(audioTrackID: #require(inspection.audioTracks.first).id)
        let extractor = AudioExtractor(directory: directory.appending(path: "audio"))
        let id = UUID()
        for cached in [false, true] {
            let audio = try await measure(cached ? "extract.cached" : "extract.cold") {
                try await extractor.extract(mediaURL: media, mediaID: id, identity: identity)
            }
            try #require(audio.reusedCache == cached)
            values["extract.chunks"] = Double(audio.chunks.count)
        }
        values["extract.duration.ms"] = Double(identity.durationMilliseconds)

        // Synthetic 60 s speech-burst PCM exercises VAD pause-aligned chunking and subtitle segmentation.
        let chunkDir = directory.appending(path: "chunker")
        try FileManager.default.createDirectory(at: chunkDir, withIntermediateDirectories: true)
        let pcmURL = chunkDir.appending(path: "speech-60s.wav")
        let pcmFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let totalFrames = 60 * 16_000
        let pcmBuffer = try #require(AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(totalFrames)))
        pcmBuffer.frameLength = AVAudioFrameCount(totalFrames)
        let samples = pcmBuffer.floatChannelData![0]
        for frame in 0..<totalFrames {
            let phase = (frame / 16_000) % 6
            if phase < 4 {
                let t = Double(frame) / 16_000
                samples[frame] = Float(0.2 * sin(2 * .pi * 220 * t) + 0.1 * sin(2 * .pi * 440 * t))
            } else {
                samples[frame] = 0
            }
        }
        try autoreleasepool { try AVAudioFile(forWriting: pcmURL, settings: pcmFormat.settings).write(from: pcmBuffer) }
        let chunkInput = try TranscriptionAudio(localURL: pcmURL, sourceStartMilliseconds: 0, durationMilliseconds: 60_000)
        let speechChunks = try await measureIO("chunker.60s") {
            try SpeechAudioChunker.chunks(from: chunkInput)
        }
        try #require(speechChunks.count >= 2)
        values["chunker.60s.chunks"] = Double(speechChunks.count)

        let rawSegments = (0..<100).map { index -> RawTranscriptionSegment in
            let base = Double(index) * 1.2
            let words = (0..<10).map { w in
                RawWordTiming(text: w == 9 ? "word\(index)." : "word\(w) ",
                              startSeconds: base + Double(w) * 0.11, endSeconds: base + Double(w) * 0.11 + 0.09,
                              probability: 0.95)
            }
            return RawTranscriptionSegment(startSeconds: base, endSeconds: base + 1.1,
                                           text: words.map(\.text).joined(), words: words)
        }
        let segAudio = try TranscriptionAudio(localURL: pcmURL, sourceStartMilliseconds: 0, durationMilliseconds: 120_000)
        var segEvidence = TranscriptionEvidence(settings: .whisperKitBaseline, audio: segAudio)
        segEvidence.segments = rawSegments
        segEvidence.outcome = .completed
        let segmented = try await measure("segmenter.1000words") {
            try SubtitleSegmenter.segment(segEvidence, sourceID: UUID(), mediaDurationMilliseconds: 120_000)
        }
        try #require(segmented.cues.count >= 100)
        values["segmenter.1000words.cues"] = Double(segmented.cues.count)

        let n = 10_000
        let source = try MediaIdentity(fileName: "source.mp4", byteCount: 123, fingerprint: String(repeating: "a", count: 64),
                                       durationMilliseconds: Int64(n * 1000), audioTrackID: 1)
        let item = TaskMediaItem(title: "source", kind: .video, source: .associated(source))
        let settings = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!, modelID: "model",
            targetLanguage: "zh-Hans", serviceID: UUID(), batchSize: 100)
        var task = ProcessingTask(items: [item], parameters: .init(transcription: .whisperKitBaseline, translation: settings))
        let entries = (0..<n).map { i in
            let start = Int64(i * 1000)
            return SubtitleImportEntry(startMilliseconds: start, endMilliseconds: start + 1000, text: "Cue \(i)")
        }
        _ = try await measure("import") {
            try task.importOriginalSubtitles(mediaID: item.id, entries: entries, origin: .file(name: "source.srt"), comparedTo: item)
        }
        let tasks = directory.appending(path: "tasks")
        let library = TaskLibrary(tasksDirectory: tasks)
        try await measureIO("save") { try library.save(task) }
        let translation = LocalTranslation()
        let queue = TaskProcessingQueue(library: library, translationPipeline: translation)
        let start = ContinuousClock.now
        try await measureIO("translation.queue") {
            try queue.start(taskID: task.id)
            await waitForCondition({
                queue.taskID == nil || library.task(for: task.id)?.items.first?.cues.first?.hasTranslation == true
            }, observe: {
                _ = queue.taskID
                _ = library.openTasks
                _ = library.entries
            })
            values["translation.firstCommit.ms"] = start.duration(to: .now).milliseconds
            await queue.waitUntilIdle()
        }
        let ids = await translation.ids
        let first = await translation.first
        values["translation.firstRequest.ms"] = start.duration(to: try #require(first)).milliseconds
        try #require(ids.count == n && Set(ids) == Set(entries.map(\.id)))
        let reopened = await measure("reopen") { TaskLibrary(tasksDirectory: tasks) }
        let saved = try #require(reopened.task(for: task.id))
        try #require(saved.status == .completed && saved.items[0].cues.allSatisfy(\.hasTranslation))
        try await measure("export.srt") {
            try await SubtitleExporter.export(cues: saved.items[0].cues, kind: .bilingual, to: directory.appending(path: "out.srt"))
        }
        let count = try #require(env["EDITS"].flatMap(Int.init))
        let before = try usage()
        var times = [Double]()
        for i in 0..<count {
            let start = ContinuousClock.now
            try reopened.commitCheckpoint(taskID: task.id) { task in
                let cue = task.items[0].cues[n - 1 - i % n]
                try task.items[0].editSubtitle(comparedTo: cue, sourceText: cue.sourceText, translationText: "修改 \(i)")
            }
            times.append(start.duration(to: .now).milliseconds)
        }
        try await reopened.flushPendingWrites(taskID: task.id)
        distribution("edit", milliseconds: times)
        values["edit.writtenMiB"] = Double(try usage().ri_diskio_byteswritten - before.ri_diskio_byteswritten) / 1048576
        let data = try Data(contentsOf: reopened.defaultURL(for: task.id))
        let final = try TaskDocumentCodec.decode(data)
        try #require(final.items[0].cues[n - 1 - (count - 1) % n].translation == .succeeded(text: "修改 \(count - 1)", sourceRevision: 1))
        values["document.MiB"] = Double(data.count) / 1048576

        // Single-cue edit write amplification on a rich task (100 chunks, 50 pending batches, 40-term brief).
        let richDir = directory.appending(path: "rich-checkpoint")
        let richLib = TaskLibrary(tasksDirectory: richDir, compactionInterval: .seconds(60))
        let richMedia = try MediaIdentity(fileName: "rich.mp4", byteCount: 1024,
            fingerprint: String(repeating: "c", count: 64), durationMilliseconds: 3_000_000, audioTrackID: 1)
        let richRanges = (0..<100).map {
            TranscriptionChunkRange(sourceStartMilliseconds: Int64($0 * 30_000), durationMilliseconds: 30_000)
        }
        var richTask = ProcessingTask(title: "Rich", items: [TaskMediaItem(title: "Rich", kind: .video, source: .associated(richMedia))],
                                      parameters: task.parameters)
        try richTask.recordStart()
        try richTask.items[0].initializeCheckpoint(parameters: richTask.parameters, ranges: richRanges)
        let dummyAudioURL = directory.appending(path: "chunk.wav")
        for chunk in try #require(richTask.items[0].checkpoint?.chunks) {
            let sourceID = try richTask.items[0].beginTranscriptionChunk(chunk.id)
            let audio = try TranscriptionAudio(localURL: dummyAudioURL, sourceStartMilliseconds: chunk.range.sourceStartMilliseconds,
                                               durationMilliseconds: chunk.range.durationMilliseconds)
            var evidence = TranscriptionEvidence(settings: richTask.parameters.transcription, audio: audio)
            evidence.outcome = .completed
            let baseSec = Double(chunk.range.sourceStartMilliseconds) / 1000
            evidence.segments = (0..<5).map { s in
                RawTranscriptionSegment(startSeconds: baseSec + Double(s * 5), endSeconds: baseSec + Double(s * 5 + 4),
                                        text: "Segment \(chunk.range.sourceStartMilliseconds) line \(s)", words: nil)
            }
            let segmented = try SubtitleSegmenter.segment(evidence, sourceID: sourceID,
                                                          mediaDurationMilliseconds: richMedia.durationMilliseconds)
            try richTask.items[0].commitTranscriptionChunk(chunk.id, result: segmented)
        }
        _ = try richTask.items[0].prepareTranslationBatches { plan in
            stride(from: 0, to: plan.untranslatedCueIDs.count, by: 10).map {
                Array(plan.untranslatedCueIDs[$0..<min($0 + 10, plan.untranslatedCueIDs.count)])
            }
        }
        richTask.items[0].translationBrief = TranslationBrief(
            synopsis: String(repeating: "Technical lecture context. ", count: 40),
            styleNotes: "Concise natural Chinese subtitles preserving technical identifiers.",
            glossary: (0..<40).map { TranslationGlossaryEntry(source: "Term\($0)", target: "术语\($0)") }
        )
        try richLib.save(richTask)
        let richItemBefore = try #require(richLib.task(for: richTask.id)).items[0]
        var richItemAfter = richItemBefore
        let richCue = richItemBefore.cues[250]
        try richItemAfter.editSubtitle(comparedTo: richCue, sourceText: richCue.sourceText, translationText: "富状态单句修改")
        try richLib.updateItem(richItemAfter, taskID: richTask.id, comparedTo: richItemBefore)
        let richJournalURL = richDir.appending(path: ".journals/\(richTask.id.uuidString).journal")
        values["edit.richCheckpoint.journalKiB"] = Double(try Data(contentsOf: richJournalURL).count) / 1024
        try #require(TaskLibrary(tasksDirectory: richDir).task(for: richTask.id)?.items[0].cues[250].translation == .succeeded(text: "富状态单句修改", sourceRevision: 1))

        // Multi-task cold open (20 tasks × 1,000 cues).
        let multiDir = directory.appending(path: "library-20")
        let multiLib = TaskLibrary(tasksDirectory: multiDir)
        let smallEntries = Array(entries.prefix(1_000))
        for index in 0..<20 {
            let mediaItem = TaskMediaItem(title: "clip-\(index)", kind: .video, source: .associated(source))
            var multiTask = ProcessingTask(title: "Task \(index)", items: [mediaItem],
                parameters: .init(transcription: .whisperKitBaseline, translation: settings))
            try multiTask.importOriginalSubtitles(mediaID: mediaItem.id, entries: smallEntries,
                origin: .file(name: "clip.srt"), comparedTo: mediaItem)
            try multiLib.save(multiTask)
        }
        let reopenedMulti = await measure("library.20.reopen") { TaskLibrary(tasksDirectory: multiDir) }
        try #require(reopenedMulti.entries.count == 20)

        // Concurrent UI edits while a translation queue is actively encoding/committing batches.
        let concurrentDir = directory.appending(path: "concurrent")
        let concurrentLib = TaskLibrary(tasksDirectory: concurrentDir)
        let concurrentEntries = Array(entries.prefix(2_000))
        var concurrentTask = ProcessingTask(items: [item], parameters: task.parameters)
        try concurrentTask.importOriginalSubtitles(mediaID: item.id, entries: concurrentEntries,
            origin: .file(name: "concurrent.srt"), comparedTo: item)
        try concurrentLib.save(concurrentTask)
        let pacedTranslation = LocalTranslation(delayMilliseconds: 15)
        let concurrentQueue = TaskProcessingQueue(library: concurrentLib, translationPipeline: pacedTranslation)
        let concurrentBefore = try usage()
        var concurrentEditTimes = [Double]()
        try await measure("concurrentEdit.queue") {
            try concurrentQueue.start(taskID: concurrentTask.id)
            for i in 0..<10 {
                try await Task.sleep(for: .milliseconds(12))
                let editStart = ContinuousClock.now
                try concurrentLib.commitCheckpoint(taskID: concurrentTask.id) { current in
                    let cue = current.items[0].cues[1999 - i]
                    try current.items[0].editSubtitle(comparedTo: cue, sourceText: cue.sourceText, translationText: "并发修改 \(i)")
                }
                concurrentEditTimes.append(editStart.duration(to: .now).milliseconds)
            }
            await concurrentQueue.waitUntilIdle()
        }
        distribution("concurrentEdit", milliseconds: concurrentEditTimes)
        values["concurrentEdit.writtenMiB"] = Double(try usage().ri_diskio_byteswritten - concurrentBefore.ri_diskio_byteswritten) / 1048576
        let concurrentSaved = try #require(TaskLibrary(tasksDirectory: concurrentDir).task(for: concurrentTask.id))
        try #require(concurrentSaved.status == .completed && concurrentSaved.items[0].cues.allSatisfy(\.hasTranslation))
        for i in 0..<10 {
            try #require(concurrentSaved.items[0].cues[1999 - i].translation == .succeeded(text: "并发修改 \(i)", sourceRevision: 1))
        }

        // SharedTaskDocuments sync path: real proofreading updateItem coalescing, spaced edits, explicit publish, and 20-doc reload.
        let syncLocal = directory.appending(path: "sync-local")
        let syncCloud = directory.appending(path: "sync-cloud/Tasks")
        let syncRecovery = directory.appending(path: "sync-recovery")
        let syncLib = TaskLibrary(tasksDirectory: syncLocal, editPublicationInterval: .milliseconds(200))
        let syncDocs = try await SharedTaskDocuments.open(directory: syncCloud, recoveryDirectory: syncRecovery)
        try await syncLib.connectSharedDocumentsAsync(syncDocs)
        try syncLib.save(final, publishingImmediately: false)
        try await syncLib.publishSharedCheckpointsAsync()
        let cloudURL = try #require(syncLib.url(for: final.id))
        var lastStamp = fileVersionStamp(at: cloudURL)
        var publishCount = 0
        syncDocs.onPublicationStateChanged = { [weak self] in
            guard let self, let stamp = self.fileVersionStamp(at: cloudURL) else { return }
            if lastStamp == nil || !stamp.0.isEqual(lastStamp!.0) || !stamp.1.isEqual(lastStamp!.1) {
                lastStamp = stamp
                publishCount += 1
            }
        }
        let burstBefore = try usage()
        var syncEditTimes = [Double]()
        for i in 0..<count {
            let currentItem = try #require(syncLib.task(for: final.id)).items[0]
            var editedItem = currentItem
            let cue = currentItem.cues[n - 1 - i % n]
            let editStart = ContinuousClock.now
            try editedItem.editSubtitle(comparedTo: cue, sourceText: cue.sourceText, translationText: "同步连续 \(i)")
            try syncLib.updateItem(editedItem, taskID: final.id, comparedTo: currentItem)
            syncEditTimes.append(editStart.duration(to: .now).milliseconds)
        }
        let burstEditWritten = Double(try usage().ri_diskio_byteswritten - burstBefore.ri_diskio_byteswritten) / 1048576
        // Wait for the scheduled edit debounce window to publish naturally.
        let burstDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !syncDocs.pendingURLs.isEmpty && ContinuousClock.now < burstDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(syncDocs.pendingURLs.isEmpty)
        distribution("sync.edit", milliseconds: syncEditTimes)
        values["sync.edit.writtenMiB"] = burstEditWritten
        values["sync.burst.publishes"] = Double(publishCount)
        values["sync.burst.totalWrittenMiB"] = Double(try usage().ri_diskio_byteswritten - burstBefore.ri_diskio_byteswritten) / 1048576

        // Spaced proofreading edits (80 ms apart, coalescing within the edit publication window).
        let spacedStartPublishes = publishCount
        let spacedBefore = try usage()
        for i in 0..<5 {
            let currentItem = try #require(syncLib.task(for: final.id)).items[0]
            var editedItem = currentItem
            let cue = currentItem.cues[i]
            try editedItem.editSubtitle(comparedTo: cue, sourceText: cue.sourceText, translationText: "同步间隔 \(i)")
            try syncLib.updateItem(editedItem, taskID: final.id, comparedTo: currentItem)
            try await Task.sleep(for: .milliseconds(80))
        }
        let spacedDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !syncDocs.pendingURLs.isEmpty && ContinuousClock.now < spacedDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(syncDocs.pendingURLs.isEmpty)
        values["sync.spaced5.publishes"] = Double(publishCount - spacedStartPublishes)
        values["sync.spaced5.writtenMiB"] = Double(try usage().ri_diskio_byteswritten - spacedBefore.ri_diskio_byteswritten) / 1048576

        let explicitItem = try #require(syncLib.task(for: final.id)).items[0]
        var explicitEdited = explicitItem
        try explicitEdited.editSubtitle(comparedTo: explicitItem.cues[0], sourceText: explicitItem.cues[0].sourceText, translationText: "显式发布")
        try syncLib.updateItem(explicitEdited, taskID: final.id, comparedTo: explicitItem)
        try await measureIO("sync.publish") { try await syncLib.publishSharedCheckpointsAsync() }

        let sharedBatchDir = directory.appending(path: "sync-batch/Tasks")
        let sharedBatchDocs = try await SharedTaskDocuments.open(directory: sharedBatchDir,
            recoveryDirectory: directory.appending(path: "sync-batch-recovery"))
        var sharedURLs = [URL]()
        for entry in reopenedMulti.entries {
            guard let t = entry.task else { continue }
            let target = sharedBatchDir.appending(path: "\(t.id.uuidString).voxline")
            try TaskDocumentCodec.encode(t).write(to: target, options: .atomic)
            sharedURLs.append(target)
        }
        let loadedShared = await measure("sync.reload20") { await sharedBatchDocs.loadTasks(sharedURLs) }
        try #require(loadedShared.count == 20 && loadedShared.allSatisfy { (try? $0.result.get()) != nil })

        // Force a second-batch failure in an isolated task, then resume from the actual saved checkpoint.
        let recovery = directory.appending(path: "recovery")
        let partial = TaskLibrary(tasksDirectory: recovery)
        var interrupted = ProcessingTask(items: [item], parameters: task.parameters)
        try interrupted.importOriginalSubtitles(mediaID: item.id, entries: Array(entries.prefix(200)),
                                                origin: .file(name: "recovery.srt"), comparedTo: item)
        try partial.save(interrupted)
        let firstBatch = LocalTranslation(interruptAfterFirst: true)
        let failing = TaskProcessingQueue(library: partial, translationPipeline: firstBatch)
        try failing.start(taskID: interrupted.id)
        await failing.waitUntilIdle()
        let accepted = await firstBatch.ids
        try #require(!accepted.isEmpty && accepted.count < 200)
        let remaining = LocalTranslation()
        try await measure("recovery.reopenAndResume") {
            let restored = TaskLibrary(tasksDirectory: recovery)
            let resumed = TaskProcessingQueue(library: restored, translationPipeline: remaining)
            try resumed.start(taskID: interrupted.id)
            await resumed.waitUntilIdle()
            try #require(restored.task(for: interrupted.id)?.status == .completed)
        }
        let resumedIDs = await remaining.ids
        try #require(accepted + resumedIDs == entries.prefix(200).map(\.id))
        values["recovery.reusedCues"] = Double(accepted.count)
    }
}
