#if os(macOS)
import SwiftUI

struct AppSettingsView: View {
    enum Tab { case appearance, models, sync, resolvers, updates }
    @State private var selectedTab = Tab.appearance

    var body: some View {
        Group {
            switch selectedTab {
            case .appearance: AppearanceSettingsView()
            case .models: ModelManagementView()
            case .sync: TaskSyncSettingsView()
            case .resolvers: MediaResolversSettingsView()
            case .updates: AppUpdatesSettingsView()
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("", selection: $selectedTab) {
                    Text(L("外观")).tag(Tab.appearance)
                    Text(L("模型管理")).tag(Tab.models)
                    Text(L("iCloud 同步")).tag(Tab.sync)
                    Text(L("媒体解析器")).tag(Tab.resolvers)
                    Text(L("更新")).tag(Tab.updates)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 600)
            }
        }
        .focusedSceneValue(\.settingsTab, $selectedTab)
        .navigationTitle(L("设置"))
    }
}
#endif
