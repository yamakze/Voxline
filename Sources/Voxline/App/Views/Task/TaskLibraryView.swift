import SwiftUI
import VoxlineCore
import VoxlineWorkflow

struct TaskLibraryDialogs: ViewModifier {
    let library: TaskLibrary
    @Binding var deleting: TaskLibrary.Entry?
    @Binding var conflictID: UUID?
    @Binding var errorMessage: String?

    func body(content: Content) -> some View {
        content
            .confirmationDialog(L("删除任务？"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { entry in
                #if os(macOS)
                let label = L("删除任务文件")
                #else
                let label = L("删除")
                #endif
                Button(label, role: .destructive) {
                    Task {
                        do { try await library.deleteAsync(entryID: entry.id) }
                        catch { errorMessage = error.localizedDescription }
                    }
                }
                Button(L("取消"), role: .cancel) {}
            } message: { entry in
                #if os(macOS)
                Text(L("删除任务文件及其字幕成果，音视频源文件保留。\n\(entry.url?.path ?? "")"))
                #else
                Text(L("将删除设备上的任务及其字幕，源媒体文件不受影响。"))
                #endif
            }
            .errorAlert(L("任务操作失败"), message: $errorMessage)
            .sheet(isPresented: Binding(get: { conflictID != nil }, set: { if !$0 { conflictID = nil } })) {
                if let conflictID { TaskConflictResolutionSheet(taskID: conflictID) { TaskSyncCoordinator.shared.refresh() } }
            }
    }
}

#if os(macOS)
struct TaskListSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let hasImage = AppearanceManager.shared.wallpaper != nil && AppearanceManager.shared.wallpaperOpacity > 0
        let base = scheme == .dark ? Color.black : .white
        content
            .padding(4)
            .background {
                let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
                if reduceTransparency {
                    shape.fill(Color.voxlineControlBackground)
                } else if hasImage {
                    // Keep the picture in focus underneath the text.
                    shape.fill(base.opacity(scheme == .dark ? 0.18 : 0.24))
                } else {
                    shape.fill(Color.voxlineControlBackground.opacity(0.72))
                }
            }
            .frame(maxWidth: 880)
    }
}

public struct TaskLibraryView: View {
    @State private var library = TaskLibrary.shared
    @State private var syncSettings = TaskSyncCoordinator.shared
    @State private var deletingEntry: TaskLibrary.Entry?
    @State private var conflictResolutionTaskID: UUID?
    @State private var errorMessage: String?
    @State private var keyboardSelection: String?
    @State private var isEditing = false
    var onSelectTask: ((ProcessingTask) -> Void)?
    var onNewTask: (() -> Void)?
    var onOpenFile: (() -> Void)?

    public init(onSelectTask: ((ProcessingTask) -> Void)? = nil, onNewTask: (() -> Void)? = nil, onOpenFile: (() -> Void)? = nil) {
        self.onSelectTask = onSelectTask; self.onNewTask = onNewTask; self.onOpenFile = onOpenFile
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let error = library.errorMessage { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
                if library.entries.isEmpty {
                    ContentUnavailableView {
                        Label(L("暂无任务"), systemImage: "waveform.and.mic")
                    } actions: {
                        HStack(spacing: 12) {
                            Button(L("新建任务"), systemImage: "plus") { onNewTask?() }.buttonStyle(.borderedProminent)
                            Button(L("打开文件…"), systemImage: "folder") { onOpenFile?() }.buttonStyle(.bordered)
                        }
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 70)
                } else {
                    LazyVStack(spacing: 0) {
                        let fileStates = syncSettings.fileStates
                        ForEach(library.entries) { entry in
                            TaskLibraryRow(
                                entry: entry, isEditing: isEditing,
                                isFirst: library.entries.first?.id == entry.id,
                                isLast: library.entries.last?.id == entry.id,
                                hasConflict: entry.url.map { fileStates[$0.standardizedFileURL] == .conflict } ?? false,
                                onOpen: { open(entry) },
                                onDelete: { deletingEntry = entry },
                                onMove: { move(entry: entry, offset: $0) },
                                onDownload: requestDownload,
                                onResolveConflict: { conflictResolutionTaskID = entry.taskID }
                            )
                            .background(keyboardSelection == entry.id ? Color.voxlineActiveCueBackground : .clear, in: .rect(cornerRadius: 8))
                            .id(entry.id)
                            if entry.id != library.entries.last?.id { Divider().opacity(0.55).padding(.horizontal, 14) }
                        }
                    }
                    .modifier(TaskListSurface())
                }
            }
            .padding(.horizontal, 28).padding(.vertical, 24).frame(maxWidth: .infinity)
        }
        .modifier(TaskListNavigation(rows: isEditing ? [] : library.entries, selection: $keyboardSelection, open: open))
        .toolbar {
            ToolbarItem(placement: .navigation) { Text(L("全部任务")).font(.headline) }
            ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }
            ToolbarItem(placement: .primaryAction) {
                if !library.entries.isEmpty {
                    Button { withAnimation(.easeInOut(duration: 0.2)) { isEditing.toggle() } } label: {
                        Text(isEditing ? L("完成") : L("编辑")).fontWeight(isEditing ? .semibold : .regular)
                    }.keyboardShortcut("e")
                }
            }
        }
        .task { await library.refresh() }
        .modifier(TaskLibraryDialogs(library: library, deleting: $deletingEntry, conflictID: $conflictResolutionTaskID, errorMessage: $errorMessage))
        .onChange(of: library.entries.isEmpty) { _, empty in if empty { isEditing = false } }
    }

    private func open(_ entry: TaskLibrary.Entry) {
        if let task = entry.task { onSelectTask?(task) }
        else if let url = entry.url { requestDownload(url) }
    }

    private func requestDownload(_ url: URL) {
        do { try syncSettings.requestDownload(url) } catch { errorMessage = error.localizedDescription }
    }

    private func move(entry: TaskLibrary.Entry, offset: Int) {
        guard let index = library.entries.firstIndex(where: { $0.id == entry.id }),
              library.entries.indices.contains(index + offset) else { return }
        let target = library.entries[index + offset]
        withAnimation(.easeInOut(duration: 0.2)) {
            do { try library.move(entryID: entry.id, to: target.id) } catch { errorMessage = error.localizedDescription }
        }
    }
}

struct TaskListNavigation<Row: Identifiable>: ViewModifier {
    let rows: [Row]
    @Binding var selection: Row.ID?
    let open: (Row) -> Void
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .focusable(!rows.isEmpty).focusEffectDisabled().focused($focused)
                .onChange(of: rows.isEmpty, initial: true) { _, empty in focused = !empty }
                .onChange(of: focused) { _, focused in if !focused { selection = nil } }
                .onKeyPress(keys: [.upArrow, .downArrow, .return, .space]) { press in
                    guard focused, press.modifiers.subtracting(.numericPad).isEmpty, !rows.isEmpty else { return .ignored }
                    let index = rows.firstIndex { $0.id == selection }
                    if press.key == .return || press.key == .space {
                        guard let index else { return .ignored }
                        if press.phase == .down { open(rows[index]) }
                    } else {
                        let down = press.key == .downArrow
                        let next = index.map { $0 + (down ? 1 : -1) } ?? (down ? 0 : rows.count - 1)
                        guard rows.indices.contains(next) else { return .handled }
                        selection = rows[next].id
                        proxy.scrollTo(rows[next].id)
                    }
                    return .handled
                }
        }
    }
}

private struct TaskLibraryRow: View {
    let entry: TaskLibrary.Entry
    let isEditing: Bool
    let isFirst: Bool
    let isLast: Bool
    let hasConflict: Bool
    let onOpen: () -> Void
    let onDelete: () -> Void
    let onMove: (Int) -> Void
    let onDownload: (URL) -> Void
    let onResolveConflict: () -> Void

    private var isPlaceholder: Bool { entry.task == nil }
    private var isRunningThis: Bool { TaskProcessingQueue.shared.taskID == entry.taskID }

    private func activateRow() {
        guard !isEditing else { return }
        onOpen()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            if isEditing {
                Button(action: onDelete) { Image(systemName: "minus.circle.fill").font(.title3).foregroundStyle(.red) }
                    .buttonStyle(.plain).help(L("删除任务")).disabled(isRunningThis)
                    .transition(.scale.combined(with: .opacity))
            }
            if isPlaceholder {
                Image(systemName: "icloud.and.arrow.down").font(.system(size: 18)).foregroundStyle(.secondary).frame(width: 24)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.title).font(.system(size: 14, weight: .medium)).foregroundStyle(.primary).lineLimit(1)
                if let task = entry.task {
                    HStack(spacing: 8) {
                        Text(L("\(task.items.count) 媒体"))
                        if case .running = task.status { Text("·"); Text(L("\(task.completedCount) 完成")) }
                        else if let started = task.startedAt {
                            Text("·")
                            Text(started.formatted(.dateTime.month(.abbreviated).day())).help(started.formatted(date: .complete, time: .shortened))
                        }
                    }
                    .font(.system(size: 12)).foregroundStyle(Color.primary.opacity(0.74)).lineLimit(1)
                } else {
                    Text(L("云端任务尚未下载完整内容与字幕。")).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                if let problem = entry.error { Text(problem).font(.caption2).foregroundStyle(.red).textSelection(.enabled) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                if hasConflict {
                    Button(action: onResolveConflict) { Label(L("解决冲突"), systemImage: "exclamationmark.triangle") }
                        .buttonStyle(.bordered).controlSize(.small).disabled(isRunningThis)
                } else if isPlaceholder, let url = entry.url {
                    Button { onDownload(url) } label: { Label(L("下载"), systemImage: "arrow.down.circle") }
                        .buttonStyle(.bordered).controlSize(.small)
                }
                if let task = entry.task { StatusSignal(taskStatus: task.status, plain: true) }
                if isEditing {
                    HStack(spacing: 4) {
                        moveButton(icon: "chevron.up", help: L("上移"), disabled: isFirst) { onMove(-1) }
                        moveButton(icon: "chevron.down", help: L("下移"), disabled: isLast) { onMove(1) }
                    }
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .hoverSurface(cornerRadius: 8)
        .contentShape(Rectangle())
        .onTapGesture { activateRow() }
        .accessibilityElement(children: isEditing ? .contain : .ignore)
        .accessibilityLabel(entry.title).accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(!isEditing ? .isButton : [])
        .accessibilityAction { activateRow() }
        .contextMenu {
            if hasConflict {
                Button(L("解决版本冲突…"), systemImage: "arrow.triangle.merge", action: onResolveConflict).disabled(isRunningThis)
            }
            if isPlaceholder, let url = entry.url {
                Button(L("请求下载云端任务"), systemImage: "icloud.and.arrow.down") { onDownload(url) }
            }
            Divider()
            Button(L("删除"), systemImage: "trash", role: .destructive, action: onDelete).disabled(isRunningThis)
        }
    }

    private func moveButton(icon: String, help: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 10, weight: .semibold)).frame(width: 24, height: 24)
                .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain).help(help).disabled(disabled)
    }

    private var accessibilityValue: String {
        var parts: [String] = []
        if hasConflict { parts.append(L("版本冲突")) }
        if let task = entry.task {
            parts.append(contentsOf: [task.status.label, L("\(task.items.count) 媒体"), L("\(task.completedCount) 完成")])
            if task.failedCount > 0 { parts.append(L("\(task.failedCount) 失败")) }
        } else { parts.append(L("云端占位")) }
        if let problem = entry.error, !problem.isEmpty { parts.append(problem) }
        return parts.joined(separator: " · ")
    }
}
#endif
