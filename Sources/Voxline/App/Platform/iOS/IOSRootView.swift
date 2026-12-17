#if os(iOS)
import SwiftUI
import VoxlineCore
import VoxlineWhisperKit

public struct IOSRootView: View {
    @State private var selectedTab: IOSTab = .tasks
    @State private var library = IOSTaskLibrary.shared
    @State private var modelManager = ModelManager.shared
    @State private var downloadActivityID: UUID?
    @Environment(\.scenePhase) private var scenePhase

    public enum IOSTab: Hashable {
        case tasks
        case settings
    }

    public init() {}

    private var hasActiveModelDownload: Bool {
        modelManager.modelStatuses.values.contains {
            if case .downloading = $0 { true } else if case .checking = $0 { true } else { false }
        }
    }

    public var body: some View {
        TabView(selection: $selectedTab) {
            IOSTaskLibraryView()
                .tabItem {
                    Label(String(localized: "任务", bundle: appLocalizationBundle), systemImage: "tray.full")
                }
                .tag(IOSTab.tasks)

            NavigationStack {
                IOSSettingsView()
            }
            .tabItem {
                Label(String(localized: "设置", bundle: appLocalizationBundle), systemImage: "gearshape")
            }
            .tag(IOSTab.settings)
        }
        .tint(Color.voxlineAccent)
        .modifier(VideoExportBar())
        .onChange(of: library.queue.taskID, initial: true) { _, _ in
            library.syncQueueActivity()
        }
        .onChange(of: hasActiveModelDownload, initial: true) { _, active in
            if active, downloadActivityID == nil {
                downloadActivityID = IOSActivityGuard.shared.begin {
                    for (id, status) in ModelManager.shared.modelStatuses {
                        if case .downloading = status { ModelManager.shared.cancelDownload(modelID: id) }
                    }
                }
            } else if !active, let id = downloadActivityID {
                downloadActivityID = nil
                IOSActivityGuard.shared.end(id)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            library.handleScenePhaseChange(to: phase)
        }
    }
}
#endif
