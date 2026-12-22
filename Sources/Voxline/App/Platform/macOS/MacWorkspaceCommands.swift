#if os(macOS)
import AppKit
import SwiftUI

struct WorkspaceFileActions {
    let createTask: () -> Void
    let openTask: () -> Void
    let navigate: (MainWindowView.NavigationItem) -> Void
}

private struct WorkspaceFileActionsKey: FocusedValueKey {
    typealias Value = WorkspaceFileActions
}

private struct SettingsTabKey: FocusedValueKey {
    typealias Value = Binding<AppSettingsView.Tab>
}

extension FocusedValues {
    var settingsTab: Binding<AppSettingsView.Tab>? {
        get { self[SettingsTabKey.self] }
        set { self[SettingsTabKey.self] = newValue }
    }

    var workspaceFiles: WorkspaceFileActions? {
        get { self[WorkspaceFileActionsKey.self] }
        set { self[WorkspaceFileActionsKey.self] = newValue }
    }
}

struct MacWorkspaceCommands: Commands {
    @FocusedValue(\.workspaceFiles) private var files

    @FocusedBinding(\.settingsTab) private var settingsTab

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            if settingsTab != nil {
                Button(L("外观")) { settingsTab = .appearance }.keyboardShortcut("1")
                Button(L("模型管理")) { settingsTab = .models }.keyboardShortcut("2")
                Button(L("存储")) { settingsTab = .storage }.keyboardShortcut("3")
                Button(L("iCloud 同步")) { settingsTab = .sync }.keyboardShortcut("4")
                Button(L("更新")) { settingsTab = .updates }.keyboardShortcut("5")
            } else {
                Button(L("全部任务")) { files?.navigate(.allTasks) }.keyboardShortcut("1").disabled(files == nil)
                Button(L("翻译服务")) { files?.navigate(.translationServices) }.keyboardShortcut("2").disabled(files == nil)
                Button(L("云端转写")) { files?.navigate(.cloudTranscriptionServices) }.keyboardShortcut("3").disabled(files == nil)
                Button(L("媒体解析器")) { files?.navigate(.mediaResolvers) }.keyboardShortcut("4").disabled(files == nil)
            }
        }
        CommandGroup(replacing: .newItem) {
            Button(String(localized: "新建任务", bundle: appLocalizationBundle)) {
                files?.createTask()
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(files == nil)

            Button(String(localized: "新建标签页", bundle: appLocalizationBundle)) {
                NSApp.sendAction(#selector(NSWindow.newWindowForTab(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("t", modifiers: .command)

            Button(String(localized: "打开任务文件…", bundle: appLocalizationBundle)) {
                files?.openTask()
            }
            .keyboardShortcut("o", modifiers: .command)
            .disabled(files == nil)
        }
    }
}
#endif
