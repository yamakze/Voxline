import VoxlineWorkflow

extension TaskSyncCoordinator {
    @MainActor static let shared: TaskSyncCoordinator = {
        #if os(macOS)
        let coordinator = TaskSyncCoordinator(library: TaskLibrary.shared)
        #else
        let coordinator = TaskSyncCoordinator(library: IOSTaskLibrary.shared.storage)
        #endif
        coordinator.onPreferenceRefresh = { folder, id in
            CommonGlossaryStore.shared.sync.connect(folder: folder, repository: id)
            PreferenceSync.proofreading.connect(folder: folder, repository: id)
        }
        return coordinator
    }()
}
