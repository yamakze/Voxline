#if os(iOS)
import UIKit
import Observation
import SwiftUI
import VoxlineCore
import VoxlineWorkflow

/// The shared task store owns results; iOS always imports into an independent Documents copy.
@MainActor @Observable
final class IOSTaskLibrary {
    static let shared = IOSTaskLibrary()
    let storage: TaskLibrary
    let queue: TaskProcessingQueue
    var errorMessage: String?
    private(set) var backgroundTask: (requestID: UUID, identifier: UIBackgroundTaskIdentifier)?
    var tasks: [ProcessingTask] {
        storage.entries.compactMap(\.task)
    }

    init(directory: URL = .documentsDirectory, pipeline: any MediaTranscriptionPipeline = ConfiguredMediaTranscriptionPipeline(),
         resourceCleanup: TaskResourceCleanup = .init()) {
        let storage = TaskLibrary(tasksDirectory: directory, resourceCleanup: resourceCleanup, asyncPublication: true)
        self.storage = storage
        queue = TaskProcessingQueue(library: storage, pipeline: pipeline, translationPipeline: ConfiguredSubtitleTranslationPipeline())
        queue.onFinish = { [weak self] in self?.endBackgroundTask() }
    }

    func load() async {
        await storage.refresh()
        let downloadRequiredMessage = SharedDocumentError.downloadRequired.localizedDescription
        let failures = storage.entries.compactMap { entry -> String? in
            guard let error = entry.error, error != downloadRequiredMessage else { return nil }
            return "\(entry.title)：\(error)"
        }
        errorMessage = ([storage.errorMessage].compactMap { $0 } + failures).joined(separator: "\n")
        if errorMessage?.isEmpty == true { errorMessage = nil }
    }

    @concurrent
    nonisolated func readImportedTask(from url: URL) async throws -> ProcessingTask {
        try Task.checkCancellation()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        var task = try TaskDocumentCodec.decode(Data(contentsOf: url))
        task.interruptRunningItems()
        try Task.checkCancellation()
        return task
    }

    func save(_ task: ProcessingTask) throws {
        guard queue.taskID != task.id else { throw QueueError.busy }
        try storage.save(task)
    }

    func startTranslation(taskID: UUID, mediaID: UUID) throws {
        guard let task = storage.task(for: taskID), task.parameters.translation != nil,
              let item = task.items.first(where: { $0.id == mediaID }),
              item.hasSourceSubtitles else {
            throw QueueError.unavailable(String(localized: "原文字幕未就绪或未启用翻译。", bundle: appLocalizationBundle))
        }
        try queue.start(taskID: taskID, mediaID: mediaID)
    }

    func task(_ id: UUID) -> ProcessingTask? { storage.task(for: id) }

    func moveTasks(fromOffsets source: IndexSet, toOffset destination: Int) throws {
        var entries = storage.entries
        // SwiftUI offsets refer to every displayed entry, including cloud placeholders.
        entries.move(fromOffsets: source, toOffset: destination)
        try storage.reorder(entryIDs: entries.map(\.id))
    }

    func handleScenePhaseChange(to phase: ScenePhase) {
        if phase == .background {
            guard queue.taskID != nil, backgroundTask == nil else { return }
            let requestID = UUID()
            let identifier = UIApplication.shared.beginBackgroundTask(withName: "VoxlineTaskProcessing") { [weak self] in
                Task { @MainActor [weak self] in
                    self?.expireBackgroundTask(requestID: requestID)
                }
            }
            if identifier == .invalid {
                // No execution time was granted; stop the queue and expose save failures.
                errorMessage = String(localized: "后台执行不可用。", bundle: appLocalizationBundle)
                do { try queue.cancel() }
                catch { errorMessage = error.localizedDescription }
            } else {
                backgroundTask = (requestID, identifier)
            }
        } else if phase == .active {
            endBackgroundTask()
        }
    }

    func expireBackgroundTask(requestID: UUID) {
        guard backgroundTask?.requestID == requestID else { return }
        do { try queue.cancel() }
        catch { errorMessage = error.localizedDescription }
        endBackgroundTask()
    }

    func endBackgroundTask() {
        guard let backgroundTask else { return }
        self.backgroundTask = nil
        UIApplication.shared.endBackgroundTask(backgroundTask.identifier)
    }
}
#endif
