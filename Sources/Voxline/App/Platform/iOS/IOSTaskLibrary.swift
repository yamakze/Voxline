#if os(iOS)
import UIKit
import Observation
import SwiftUI
import VoxlineCore
import VoxlineWorkflow

/// Coordinates iOS screen idle timer and background execution claims across queue, exports, and downloads.
@MainActor
final class IOSActivityGuard {
    static let shared = IOSActivityGuard()
    private(set) var backgroundTask: (requestID: UUID, identifier: UIBackgroundTaskIdentifier)?
    private var activities: [UUID: () -> Void] = [:]
    private var inBackground = false
    var onUnavailable: (() -> Void)?

    var hasActiveWork: Bool { !activities.isEmpty }

    func begin(onExpire: @escaping () -> Void) -> UUID {
        let id = UUID()
        activities[id] = onExpire
        UIApplication.shared.isIdleTimerDisabled = true
        if inBackground, backgroundTask == nil { claimBackgroundTask() }
        return id
    }

    func end(_ id: UUID) {
        guard activities.removeValue(forKey: id) != nil else { return }
        if activities.isEmpty {
            UIApplication.shared.isIdleTimerDisabled = false
            endBackgroundTask()
        }
    }

    func handleScenePhaseChange(to phase: ScenePhase) {
        inBackground = phase == .background
        if phase == .background {
            guard !activities.isEmpty, backgroundTask == nil else { return }
            claimBackgroundTask()
        } else if phase == .active {
            endBackgroundTask()
        }
    }

    func expireBackgroundTask(requestID: UUID) {
        guard backgroundTask?.requestID == requestID else { return }
        for handler in Array(activities.values) { handler() }
        endBackgroundTask()
    }

    func endBackgroundTask() {
        guard let backgroundTask else { return }
        self.backgroundTask = nil
        UIApplication.shared.endBackgroundTask(backgroundTask.identifier)
    }

    private func claimBackgroundTask() {
        let requestID = UUID()
        let identifier = UIApplication.shared.beginBackgroundTask(withName: "VoxlineTaskProcessing") { [weak self] in
            Task { @MainActor [weak self] in
                self?.expireBackgroundTask(requestID: requestID)
            }
        }
        if identifier == .invalid {
            onUnavailable?()
            for handler in Array(activities.values) { handler() }
        } else {
            backgroundTask = (requestID, identifier)
        }
    }
}

/// The shared task store owns results; iOS always imports into an independent Documents copy.
@MainActor @Observable
final class IOSTaskLibrary {
    static let shared = IOSTaskLibrary(activityGuard: .shared)
    let storage: TaskLibrary
    let queue: TaskProcessingQueue
    var errorMessage: String?
    private let activityGuard: IOSActivityGuard
    private var queueActivityID: UUID?
    var backgroundTask: (requestID: UUID, identifier: UIBackgroundTaskIdentifier)? { activityGuard.backgroundTask }
    var tasks: [ProcessingTask] {
        storage.entries.compactMap(\.task)
    }

    init(directory: URL = .documentsDirectory, pipeline: any MediaTranscriptionPipeline = ConfiguredMediaTranscriptionPipeline(),
         resourceCleanup: TaskResourceCleanup = .init(), activityGuard: IOSActivityGuard = IOSActivityGuard()) {
        let storage = TaskLibrary(tasksDirectory: directory, resourceCleanup: resourceCleanup)
        self.storage = storage
        self.activityGuard = activityGuard
        queue = TaskProcessingQueue(library: storage, pipeline: pipeline, translationPipeline: ConfiguredSubtitleTranslationPipeline())
        activityGuard.onUnavailable = { [weak self] in
            self?.errorMessage = String(localized: "后台执行不可用。", bundle: appLocalizationBundle)
        }
        queue.onFinish = { [weak self] in self?.syncQueueActivity() }
    }

    func load() async {
        await storage.refresh()
        let failures = storage.entries.compactMap { entry -> String? in
            guard case .unreadable(let error) = entry.failure else { return nil }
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

    func syncQueueActivity() {
        if queue.taskID != nil {
            guard queueActivityID == nil else { return }
            queueActivityID = activityGuard.begin { [weak self] in
                guard let self else { return }
                do { try self.queue.cancel() }
                catch { self.errorMessage = error.localizedDescription }
            }
        } else if let id = queueActivityID {
            queueActivityID = nil
            activityGuard.end(id)
        }
    }

    func handleScenePhaseChange(to phase: ScenePhase) {
        syncQueueActivity()
        activityGuard.handleScenePhaseChange(to: phase)
    }

    func expireBackgroundTask(requestID: UUID) {
        activityGuard.expireBackgroundTask(requestID: requestID)
    }

    func endBackgroundTask() {
        activityGuard.endBackgroundTask()
    }
}
#endif
