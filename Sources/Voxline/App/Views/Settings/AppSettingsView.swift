#if os(macOS)
import SwiftUI

struct AppSettingsView: View {
    enum Tab { case appearance, models, storage, sync, updates }
    @State private var selectedTab = Tab.appearance

    var body: some View {
        Group {
            switch selectedTab {
            case .appearance: AppearanceSettingsView()
            case .models: ModelManagementView()
            case .storage: StorageManagementView(onOpenModels: { selectedTab = .models })
            case .sync: TaskSyncSettingsView()
            case .updates: AppUpdatesSettingsView()
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("", selection: $selectedTab) {
                    Text(L("外观")).tag(Tab.appearance)
                    Text(L("模型管理")).tag(Tab.models)
                    Text(L("存储")).tag(Tab.storage)
                    Text(L("iCloud 同步")).tag(Tab.sync)
                    Text(L("更新")).tag(Tab.updates)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 580)
            }
        }
        .focusedSceneValue(\.settingsTab, $selectedTab)
        .navigationTitle(L("设置"))
    }
}
#endif
