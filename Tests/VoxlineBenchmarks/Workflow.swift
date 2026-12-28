import Foundation
import Testing
import VoxlineCore
import VoxlineMedia
import VoxlineTranslation
import VoxlineWorkflow

private actor LocalTranslation: SubtitleTranslationPipeline {
    let interruptAfterFirst: Bool
    nonisolated var supportsConcurrentRequests: Bool { !interruptAfterFirst }
    init(interruptAfterFirst: Bool = false) { self.interruptAfterFirst = interruptAfterFirst }
    var ids: [UUID] = []
    var first: ContinuousClock.Instant?
    func translate(settings: TranslationSettings, request: SubtitleTranslationRequest) async throws -> [TranslationBatchOutput] {
        if interruptAfterFirst && !ids.isEmpty { throw SubtitleTranslationError.invalidResponse }
        if first == nil { first = .now }
        ids.append(contentsOf: request.inputs.map(\.cueID))
        return request.inputs.map { .init(cueID: $0.cueID, text: "译文 " + $0.sourceText) }
    }
}

extension Benchmark {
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
        try await measure("save") { try library.save(task) }
        let translation = LocalTranslation()
        let queue = TaskProcessingQueue(library: library, translationPipeline: translation)
        let start = ContinuousClock.now
        try await measure("translation.queue") {
            try queue.start(taskID: task.id)
            while queue.taskID != nil && library.task(for: task.id)?.items.first?.cues.first?.hasTranslation != true {
                try await Task.sleep(for: .milliseconds(10))
            }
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
        distribution("edit", milliseconds: times)
        values["edit.writtenMiB"] = Double(try usage().ri_diskio_byteswritten - before.ri_diskio_byteswritten) / 1048576
        let data = try Data(contentsOf: reopened.defaultURL(for: task.id))
        let final = try TaskDocumentCodec.decode(data)
        try #require(final.items[0].cues[n - 1 - (count - 1) % n].translation == .succeeded(text: "修改 \(count - 1)", sourceRevision: 1))
        values["document.MiB"] = Double(data.count) / 1048576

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
