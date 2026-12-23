#if os(iOS)
import SwiftUI
import VoxlineCore

struct IOSSettingsView: View {
    #if DEBUG && targetEnvironment(simulator)
    @State private var showResolvers = IOSPreviewScene.current == .resolvers
    @State private var showStorage = IOSPreviewScene.current == .storage
    @State private var showAppearance = IOSPreviewScene.current == .appearance
    #endif
    var body: some View {
        Form {
            Section(String(localized: "外观", bundle: appLocalizationBundle)) {
                NavigationLink { AppearanceSettingsView() } label: { Label(String(localized: "外观", bundle: appLocalizationBundle), systemImage: "paintbrush") }
            }
            Section(String(localized: "本地处理", bundle: appLocalizationBundle)) {
                NavigationLink { ModelManagementView() } label: { Label(String(localized: "模型管理", bundle: appLocalizationBundle), systemImage: "cpu") }
                NavigationLink { StorageManagementView() } label: { Label(String(localized: "存储管理", bundle: appLocalizationBundle), systemImage: "internaldrive") }
                NavigationLink { IOSAppleLanguagesView() } label: { Label(String(localized: "Apple 本机翻译", bundle: appLocalizationBundle), systemImage: "character.book.closed") }
                NavigationLink { MediaResolversSettingsView() } label: { Label(String(localized: "媒体解析器", bundle: appLocalizationBundle), systemImage: "puzzlepiece.extension") }
            }
            Section(String(localized: "同步", bundle: appLocalizationBundle)) {
                NavigationLink { TaskSyncSettingsView() } label: { Label(String(localized: "iCloud 同步", bundle: appLocalizationBundle), systemImage: "arrow.triangle.2.circlepath") }
            }
            Section(String(localized: "云端服务", bundle: appLocalizationBundle)) {
                NavigationLink { CloudTranscriptionServicesSettingsView() } label: { Label(String(localized: "云端转写服务", bundle: appLocalizationBundle), systemImage: "waveform.badge.mic") }
                NavigationLink { TranslationServicesSettingsView() } label: { Label(String(localized: "翻译服务", bundle: appLocalizationBundle), systemImage: "character.book.closed") }
            }
            Section(String(localized: "更新", bundle: appLocalizationBundle)) {
                NavigationLink { AppUpdatesSettingsView() } label: { Label(String(localized: "检查更新", bundle: appLocalizationBundle), systemImage: "arrow.clockwise.circle") }
            }
        }
        .navigationTitle(String(localized: "设置", bundle: appLocalizationBundle))
        #if DEBUG && targetEnvironment(simulator)
        .navigationDestination(isPresented: $showResolvers) { MediaResolversSettingsView() }
        .navigationDestination(isPresented: $showStorage) { StorageManagementView() }
        .navigationDestination(isPresented: $showAppearance) { AppearanceSettingsView() }
        #endif
    }
}

struct IOSAppleLanguagesView: View {
    @State private var source = "en"
    @State private var target = "zh-Hans"
    @State private var batchSize = TranslationSettings.defaultBatchSize

    var body: some View {
        Form {
            Section(String(localized: "语言准备", bundle: appLocalizationBundle)) {
                AppleTranslationLanguageSettings(source: $source, target: $target, batchSize: $batchSize)
            }
        }
        .navigationTitle(String(localized: "Apple 本机翻译", bundle: appLocalizationBundle))
    }
}
#endif
