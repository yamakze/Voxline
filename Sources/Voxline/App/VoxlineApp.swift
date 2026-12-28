import SwiftUI
import VoxlineWorkflow
#if os(macOS)
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        VoxlineIconManager.shared.ensureDockIconIsSet()
        MacUpdater.shared.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        TaskLibrary.shared.flushPendingWritesSync()
    }
}
#elseif os(iOS)
import UIKit
import VoxlineWhisperKit
#endif

@main
struct VoxlineApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var appearanceManager = AppearanceManager.shared
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    init() {
        VoxlineIconManager.shared.ensureDockIconIsSet()
    }
    #endif

    var body: some Scene {
        #if os(macOS)
        WindowGroup(id: "workspace") {
            MainWindowView()
                .preferredColorScheme(appearanceManager.mode.colorScheme)
                .tint(appearanceManager.tintOverride)
                .task { await TaskSyncCoordinator.shared.restoreAsync() }
                .onChange(of: appearanceManager.proofreadingStyle) { _, _ in PreferenceSync.proofreading.localChange() }
                .onReceive(NotificationCenter.default.publisher(for: .NSUbiquityIdentityDidChange)) { _ in
                    Task { await TaskSyncCoordinator.shared.becameActive() }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { Task { await TaskSyncCoordinator.shared.becameActive() } }
                    else if phase == .background { Task { await TaskLibrary.shared.persistPendingChanges() } }
                }
        }
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(width: 1140, height: 740)
        .commands {
            MacWorkspaceCommands()
            MacProofreadingCommands()
            CommandGroup(after: .appInfo) {
                MacCheckForUpdatesButton()
            }
        }

        // Keep Settings on the neutral system surface; tint and wallpaper belong only to the workspace and appearance preview to avoid nested backgrounds.
        Settings {
            AppSettingsView()
                .preferredColorScheme(appearanceManager.mode.colorScheme)
                .tint(appearanceManager.tintOverride)
                .frame(minWidth: 720, minHeight: 520)
        }
        #elseif os(iOS)
        WindowGroup {
            IOSRootView()
                .preferredColorScheme(appearanceManager.mode.colorScheme)
                .tint(appearanceManager.tintOverride)
                .background(AppleTranslationSessionHost())
                .task { await TaskSyncCoordinator.shared.restoreAsync() }
                .onChange(of: appearanceManager.proofreadingStyle) { _, _ in PreferenceSync.proofreading.localChange() }
                .onReceive(NotificationCenter.default.publisher(for: .NSUbiquityIdentityDidChange)) { _ in
                    Task { await TaskSyncCoordinator.shared.becameActive() }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { Task { await TaskSyncCoordinator.shared.becameActive() } }
                    else if phase == .background { Task { await IOSTaskLibrary.shared.storage.persistPendingChanges() } }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    Task { await WhisperModelStore.shared.unloadIfIdle() }
                }
        }
        #endif
    }
}
