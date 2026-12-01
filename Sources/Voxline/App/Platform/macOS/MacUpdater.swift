#if os(macOS)
import AppKit
import Combine
import Observation
import Sparkle
import VoxlineWorkflow

@MainActor
@Observable
final class MacUpdater: NSObject, SPUUpdaterDelegate {
    static let shared = MacUpdater()
    private(set) var canCheckForUpdates = false
    private(set) var isConfigured = false
    private(set) var automaticallyChecksForUpdates = false
    private(set) var automaticallyDownloadsUpdates = false
    private(set) var errorMessage: String?
    @ObservationIgnored private var controller: SPUStandardUpdaterController!
    @ObservationIgnored private var deferredInstallation: Task<Void, Never>?
    @ObservationIgnored private var observations: [AnyCancellable] = []

    private override init() {
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        observations = [
            controller.updater.publisher(for: \.canCheckForUpdates).sink { [weak self] in self?.canCheckForUpdates = $0 },
            controller.updater.publisher(for: \.automaticallyChecksForUpdates).sink { [weak self] in self?.automaticallyChecksForUpdates = $0 },
            controller.updater.publisher(for: \.automaticallyDownloadsUpdates).sink { [weak self] in self?.automaticallyDownloadsUpdates = $0 }
        ]
    }

    func start() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        guard Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String != nil else {
            isConfigured = false
            return
        }
        do { try controller.updater.start(); isConfigured = true; errorMessage = nil }
        catch { errorMessage = error.localizedDescription }
    }

    func checkForUpdates() { controller.checkForUpdates(nil) }
    func setAutomaticChecking(_ enabled: Bool) { controller.updater.automaticallyChecksForUpdates = enabled }
    func setAutomaticDownloads(_ enabled: Bool) { controller.updater.automaticallyDownloadsUpdates = enabled }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        deferredInstallation?.cancel()
        deferredInstallation = nil
        guard TaskProcessingQueue.shared.taskID != nil else { return false }
        deferredInstallation = Task { @MainActor in
            while TaskProcessingQueue.shared.taskID != nil {
                await TaskProcessingQueue.shared.waitUntilIdle()
            }
            guard !Task.isCancelled else { return }
            deferredInstallation = nil
            installHandler()
        }
        return true
    }
}
#endif
