#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VoxlineCore
import VoxlineMedia
import VoxlineTranslation
import VoxlineWorkflow

public struct MainWindowView: View {
    @State private var library = TaskLibrary.shared
    @State private var translationStore = TranslationServiceStore.shared
    @State private var cloudStore = CloudTranscriptionServiceStore.shared
    @State private var resolverStore = MediaResolverStore.shared
    @State private var selectedTab: NavigationItem = .allTasks
    @State private var selectedMediaID: UUID?
    @State private var configurationTask: ProcessingTask?
    @State private var isOpeningFile = false
    @State private var newTaskDraft: ProcessingTask?
    @State private var errorMessage: String?
    @State private var proofreadingSession = ProofreadingSession(previewKind: .source)
    @State private var openedScopedURLs: [URL] = []
    @State private var isTabBarVisible = false

    public init() {}

    public enum NavigationItem: Hashable {
        case allTasks, task(UUID), translationServices, cloudTranscriptionServices, mediaResolvers
    }

    public var body: some View {
        NavigationSplitView {
            sidebarContent.navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 280)
        } detail: {
            detailContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .scrollContentBackground(.hidden)
                .background { MainWindowAmbientBackground().ignoresSafeArea() }
                // Keep single-tab workspaces borderless over wallpapers, but restore unified toolbar chrome when the native tab bar or proofreading player is shown.
                .toolbarBackground(selectedMediaID == nil && !isTabBarVisible ? .hidden : .visible, for: .windowToolbar)
        }
        .navigationTitle(windowTitle)
        .background(WindowTabBarObserver(isTabBarVisible: $isTabBarVisible))
        .background(AppleTranslationSessionHost())
        .modifier(VideoExportBar())
        .tint(AppearanceManager.shared.tintOverride)
        .frame(minWidth: 1100, minHeight: 700)
        .focusedSceneValue(\.workspaceFiles, WorkspaceFileActions(createTask: createTask, openTask: openTask, navigate: selectNavigation))
        .fileImporter(isPresented: $isOpeningFile, allowedContentTypes: [.voxlineTask]) { result in
            switch result {
            case .success(let url): openTaskFile(at: url)
            case .failure(let err): errorMessage = err.localizedDescription
            }
        }
        .sheet(item: $newTaskDraft) { draft in
            TaskConfigurationView(task: { draft }) { prepared in
                try library.save(prepared)
                selectedMediaID = nil
                selectedTab = .task(prepared.id)
            }
        }
        .sheet(item: $configurationTask) { original in
            TaskConfigurationView(task: { library.task(for: original.id) ?? original }) { prepared in
                guard TaskProcessingQueue.shared.taskID != prepared.id else { throw QueueError.busy }
                try library.save(prepared)
            }
        }
        .errorAlert(L("任务操作失败"), message: $errorMessage)
        .task { await resolverStore.load() }
        .onDisappear {
            for url in openedScopedURLs { url.stopAccessingSecurityScopedResource() }
            openedScopedURLs.removeAll()
        }
    }

    private var sidebarContent: some View {
        List(selection: Binding(get: { selectedTab }, set: { selectNavigation($0) })) {
            Section(L("任务")) {
                sidebarLink(.allTasks, title: L("全部任务"), icon: "tray.full", count: library.entries.count)
            }
            Section(L("服务")) {
                sidebarLink(.translationServices, title: L("翻译服务"), icon: "character.book.closed", count: translationStore.services.count)
                sidebarLink(.cloudTranscriptionServices, title: L("云端转写"), icon: "waveform.badge.mic", count: cloudStore.services.count)
                sidebarLink(.mediaResolvers, title: L("媒体解析器"), icon: "puzzlepiece.extension", count: resolverStore.resolvers.count)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button(action: createTask) {
                    Label(L("新建任务"), systemImage: "plus").font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(.plain).foregroundStyle(.tint)
                Spacer()
                Button(action: openTask) { Image(systemName: "folder").font(.system(size: 13)).foregroundStyle(.secondary) }
                    .buttonStyle(.plain).help(L("打开已有 .voxline 任务文件"))
            }
            .padding(.horizontal, 16).padding(.vertical, 12).background(.regularMaterial)
        }
    }

    private func sidebarLink(_ item: NavigationItem, title: String, icon: String, count: Int) -> some View {
        NavigationLink(value: item) {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
                if count > 0 { Text("\(count)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
            }
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch selectedTab {
        case .allTasks:
            TaskLibraryView(onSelectTask: { selectNavigation(.task($0.id)) }, onNewTask: createTask, onOpenFile: openTask)
        case .task(let taskID):
            if let task = library.task(for: taskID) { taskWorkspaceView(task: task) }
            else { ContentUnavailableView(L("任务未找到"), systemImage: "exclamationmark.triangle") }
        case .translationServices: TranslationServicesSettingsView()
        case .cloudTranscriptionServices: CloudTranscriptionServicesSettingsView()
        case .mediaResolvers: MediaResolversSettingsView()
        }
    }

    @ViewBuilder
    private func taskWorkspaceView(task: ProcessingTask) -> some View {
        if let mediaID = selectedMediaID, let mediaIndex = task.items.firstIndex(where: { $0.id == mediaID }) {
            MediaDetailProofreadingView(
                taskID: task.id,
                initialOutputKind: !task.items[mediaIndex].cues.isEmpty && task.items[mediaIndex].cues.allSatisfy(\.hasTranslation) ? .bilingual : .source,
                item: task.items[mediaIndex],
                session: proofreadingSession,
                onCommit: { try library.updateItem($0, taskID: task.id, comparedTo: $1) },
                onBack: { do { try commitProofreadingDraft(); selectedMediaID = nil } catch { errorMessage = error.localizedDescription } }
            )
            .id("\(task.id)/\(mediaID)")
        } else {
            TaskDetailView(task: task) { item in
                proofreadingSession = ProofreadingSession(previewKind: item.cues.contains(where: \.hasTranslation) ? .bilingual : .source)
                selectedMediaID = item.id
            }
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button { selectedTab = .allTasks } label: { Image(systemName: "chevron.left") }.keyboardShortcut("[").help(L("返回全部任务 (⌘[)"))
                }
                ToolbarItem(placement: .principal) { Text(task.title).font(.headline).lineLimit(1) }
                ToolbarItemGroup(placement: .primaryAction) {
                    if TaskProcessingQueue.shared.taskID == task.id {
                        Button(TaskProcessingQueue.shared.isCancelling ? L("正在取消…") : L("取消任务"), systemImage: "stop.fill") {
                            do { try TaskProcessingQueue.shared.cancel() } catch { errorMessage = error.localizedDescription }
                        }
                        .keyboardShortcut(".", modifiers: [.command, .shift])
                        .disabled(TaskProcessingQueue.shared.isCancelling)
                    } else {
                        Button(task.startedAt == nil ? L("开始处理") : L("继续处理"), systemImage: "play.fill") {
                            do { try TaskProcessingQueue.shared.start(taskID: task.id) } catch { errorMessage = error.localizedDescription }
                        }
                        .keyboardShortcut("r").buttonStyle(.borderedProminent)
                        .disabled(TaskProcessingQueue.shared.taskID != nil || task.items.isEmpty || task.status == .completed)
                    }
                    if TaskProcessingQueue.shared.taskID != task.id {
                        Button(L("调整参数"), systemImage: "slider.horizontal.3") { configurationTask = task }.keyboardShortcut("e")
                    }
                }
            }
        }
    }

    private func openTaskFile(at url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        do {
            var task = try TaskDocumentCodec.decode(Data(contentsOf: url))
            task.interruptRunningItems()
            try commitProofreadingDraft()
            library.register(task, at: url)
            if access { openedScopedURLs.append(url) }
            selectedMediaID = nil
            selectedTab = .task(task.id)
        } catch {
            if access { url.stopAccessingSecurityScopedResource() }
            errorMessage = error.localizedDescription
        }
    }

    private func selectNavigation(_ destination: NavigationItem) {
        guard destination != selectedTab else { return }
        do { try commitProofreadingDraft(); selectedMediaID = nil; selectedTab = destination }
        catch { errorMessage = error.localizedDescription }
    }

    private func createTask() {
        do { try commitProofreadingDraft(); newTaskDraft = ProcessingTask() }
        catch { errorMessage = error.localizedDescription }
    }

    private func openTask() {
        do { try commitProofreadingDraft(); isOpeningFile = true }
        catch { errorMessage = error.localizedDescription }
    }

    private var windowTitle: String {
        switch selectedTab {
        case .allTasks: L("全部任务")
        case .task(let taskID):
            if let task = library.task(for: taskID) {
                if let mediaID = selectedMediaID, let item = task.items.first(where: { $0.id == mediaID }) {
                    item.title
                } else {
                    task.title
                }
            } else {
                L("全部任务")
            }
        case .translationServices: L("翻译服务")
        case .cloudTranscriptionServices: L("云端转写")
        case .mediaResolvers: L("媒体解析器")
        }
    }

    private func commitProofreadingDraft() throws {
        guard proofreadingSession.editingSnapshot != nil else { return }
        guard case .task(let taskID) = selectedTab,
              let item = library.task(for: taskID)?.items.first(where: { $0.id == selectedMediaID }) else {
            throw TaskValidationError.taskChanged
        }
        try proofreadingSession.saveEditing(in: item) { try library.updateItem($0, taskID: taskID, comparedTo: $1) }
    }
}

private struct WindowTabBarObserver: NSViewRepresentable {
    @Binding var isTabBarVisible: Bool

    @MainActor
    final class Coordinator {
        private weak var observedWindow: NSWindow?
        private var tabGroupObservation: NSKeyValueObservation?
        private var accessoryObservation: NSKeyValueObservation?
        private var windowsObservation: NSKeyValueObservation?
        private var visibilityObservation: NSKeyValueObservation?
        var onChange: (Bool) -> Void = { _ in }

        func attach(to window: NSWindow?) {
            guard observedWindow !== window else { return }
            observedWindow = window
            tabGroupObservation = nil
            accessoryObservation = nil
            windowsObservation = nil
            visibilityObservation = nil
            guard let window else {
                Task { @MainActor [weak self] in self?.onChange(false) }
                return
            }
            tabGroupObservation = window.observe(\.tabGroup, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.observeTabGroup() }
            }
            accessoryObservation = window.observe(\.titlebarAccessoryViewControllers, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.refresh() }
            }
        }

        private func observeTabGroup() {
            windowsObservation = nil
            visibilityObservation = nil
            guard let tabGroup = observedWindow?.tabGroup else {
                onChange(false)
                return
            }
            windowsObservation = tabGroup.observe(\.windows, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.refresh() }
            }
            visibilityObservation = tabGroup.observe(\.isTabBarVisible, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.refresh() }
            }
            refresh()
        }

        private func refresh() {
            let visible = observedWindow.map {
                $0.tabGroup?.isTabBarVisible == true || ($0.tabGroup?.windows.count ?? 0) > 1
            } ?? false
            onChange(visible)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        let coordinator = context.coordinator
        coordinator.onChange = { visible in
            if isTabBarVisible != visible { isTabBarVisible = visible }
        }
        view.onWindowChange = { window in coordinator.attach(to: window) }
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onChange = { visible in
            if isTabBarVisible != visible { isTabBarVisible = visible }
        }
        view.onWindowChange = { window in coordinator.attach(to: window) }
        coordinator.attach(to: view.window)
    }

    final class ObserverView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }
}
#endif
