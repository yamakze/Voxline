#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import VoxlineCore
import VoxlineWorkflow

struct IOSTaskLibraryView: View {
    @State private var library = IOSTaskLibrary.shared
    @State private var syncSettings = TaskSyncCoordinator.shared
    @State private var importOperation: Task<Void, Never>?
    @State private var importing = false
    @State private var deletingEntry: TaskLibrary.Entry?
    @State private var replacement: ProcessingTask?
    @State private var newTaskDraft: ProcessingTask?
    @State private var navigationPath = NavigationPath()
    @State private var sharing = IOSExportHelper()
    @State private var conflictResolutionTaskID: UUID?

    #if DEBUG && targetEnvironment(simulator)
    init() {
        if let scene = IOSPreviewScene.current, [.detail, .proofreading].contains(scene),
           let task = IOSTaskLibrary.shared.tasks.first(where: { !$0.items.isEmpty && $0.items[0].hasSourceSubtitles }) {
            _navigationPath = State(initialValue: NavigationPath([task.id]))
        }
    }
    #endif

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                if library.storage.entries.isEmpty { emptyStateView } else { taskList }
            }
            .navigationTitle(L("任务"))
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: UUID.self) { IOSTaskDetailView(library: library, taskID: $0) }
            .toolbar {
                if !library.storage.entries.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button { newTaskDraft = ProcessingTask() } label: { Label(L("新建任务"), systemImage: "plus") }
                            Button { importing = true } label: { Label(L("导入任务文件…"), systemImage: "square.and.arrow.down") }
                        } label: {
                            Image(systemName: "plus.circle.fill").font(.title3).foregroundStyle(Color.voxlineAccent)
                        }
                        .menuIndicator(.hidden)
                        .accessibilityLabel(L("新建或导入任务"))
                    }
                }
            }
            .sheet(item: $newTaskDraft) { draft in
                TaskConfigurationView(task: { draft }) { prepared in
                    try library.save(prepared)
                    newTaskDraft = nil
                    navigationPath.append(prepared.id)
                }
            }
            .sheet(item: $sharing.file) { ShareActivitySheet(file: $0) }
            .modifier(TaskLibraryDialogs(library: library.storage, deleting: $deletingEntry,
                conflictID: $conflictResolutionTaskID, errorMessage: $library.errorMessage))
            .fileImporter(isPresented: $importing, allowedContentTypes: [.voxlineTask, .json]) { result in
                switch result {
                case .success(let url): importTask(url)
                case .failure(let error): library.errorMessage = error.localizedDescription
                }
            }
            .task { await library.load() }
            .onDisappear { importOperation?.cancel(); sharing.cancel() }
            .onOpenURL { importTask($0) }
            .alert(L("替换现有任务？"), isPresented: Binding(get: { replacement != nil }, set: { if !$0 { replacement = nil } })) {
                Button(L("取消"), role: .cancel) { replacement = nil }
                Button(L("替换"), role: .destructive) {
                    do { if let replacement { try library.save(replacement) }; replacement = nil }
                    catch { library.errorMessage = error.localizedDescription }
                }
            } message: { Text(L("导入的版本将覆盖此任务中已有的字幕和校对修改。")) }
        }
    }

    private var emptyStateView: some View {
        ScrollView {
            VStack(spacing: 28) {
                VStack(spacing: 14) {
                    Image(systemName: "waveform.and.mic")
                        .font(.system(size: 52, weight: .medium))
                        .foregroundStyle(Color.voxlineAccent)
                        .accessibilityHidden(true)
                    Text(L("创建第一份字幕")).font(.title2.bold())
                    Text(L("添加音频、视频或媒体链接，生成字幕后即可校对、翻译和导出。"))
                        .font(.body).foregroundStyle(.secondary)
                }
                VStack(spacing: 10) {
                    Button { newTaskDraft = ProcessingTask() } label: {
                        Label(L("新建任务"), systemImage: "plus").font(.headline).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    Button { importing = true } label: {
                        Label(L("导入任务文件…"), systemImage: "square.and.arrow.down")
                            .frame(minHeight: 44)
                    }
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 320)
            .padding(28)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private var taskList: some View {
        List {
            let fileStates = syncSettings.fileStates
            ForEach(library.storage.entries) { entry in
                let fileState = entry.url.flatMap { fileStates[$0.standardizedFileURL] }
                let isPlaceholder = entry.task == nil || fileState == .notDownloaded
                if let task = entry.task, !isPlaceholder {
                    Button { navigationPath.append(task.id) } label: { taskRow(task, fileState: fileState) }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 14, trailing: 16))
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(L("删除"), systemImage: "trash", role: .destructive) { deletingEntry = entry }.disabled(library.queue.taskID == task.id)
                            Button(L("分享"), systemImage: "square.and.arrow.up") { shareTask(task) }.tint(.blue)
                            if fileState == .conflict {
                                Button(L("解决冲突"), systemImage: "exclamationmark.triangle") { conflictResolutionTaskID = task.id }.tint(.orange)
                            }
                        }
                        .contextMenu {
                            if fileState == .conflict {
                                Button(L("解决版本冲突…"), systemImage: "exclamationmark.triangle") { conflictResolutionTaskID = task.id }
                                Divider()
                            }
                            Button(L("分享任务文件 (.voxline)"), systemImage: "square.and.arrow.up") { shareTask(task) }
                            Divider()
                            Button(L("删除任务"), systemImage: "trash", role: .destructive) { deletingEntry = entry }.disabled(library.queue.taskID == task.id)
                        }
                } else {
                    placeholderEntryRow(entry: entry, fileState: fileState)
                        .contextMenu {
                            if fileState == .conflict {
                                Button(L("解决版本冲突…"), systemImage: "exclamationmark.triangle") { conflictResolutionTaskID = entry.taskID }
                                Divider()
                            }
                            if let url = entry.url {
                                Button(L("从云端下载"), systemImage: "arrow.down.circle") { downloadPlaceholder(url: url) }
                            }
                        }
                }
            }
            .onMove { source, destination in
                do { try library.moveTasks(fromOffsets: source, toOffset: destination) }
                catch { library.errorMessage = error.localizedDescription }
            }
        }
        .listStyle(.insetGrouped)
        .contentMargins(.top, 12, for: .scrollContent)
    }

    private func placeholderEntryRow(entry: TaskLibrary.Entry, fileState: TaskSyncCoordinator.FileState?) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "icloud.and.arrow.down").font(.title3).foregroundStyle(.secondary)
                .frame(width: 32, height: 32).background(Color.secondary.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(entry.title).font(.headline).lineLimit(1)
                    if let fileState { SyncFileStatusBadge(state: fileState) }
                }
                Text(L("云端任务尚未下载完整内容与字幕。")).font(.caption2).foregroundStyle(.secondary)
                if let problem = entry.error { Text(problem).font(.caption2).foregroundStyle(.red) }
            }
            Spacer()
            if fileState == .conflict {
                Button(L("解决冲突")) { conflictResolutionTaskID = entry.taskID }.buttonStyle(.bordered).controlSize(.small)
            } else if let url = entry.url {
                Button(L("下载"), systemImage: "arrow.down.circle") { downloadPlaceholder(url: url) }.buttonStyle(.bordered).controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }

    private func taskRow(_ task: ProcessingTask, fileState: TaskSyncCoordinator.FileState?) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(task.title).font(.body.weight(.semibold)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Text(L("\(task.items.count) 媒体"))
                    if case .running = task.status { Text("·"); Text(L("\(task.completedCount) 完成")) }
                    else if let started = task.startedAt { Text("·"); Text(started.formatted(.dateTime.month(.abbreviated).day())) }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let fileState { SyncFileStatusBadge(state: fileState) }
            StatusSignal(taskStatus: task.status)
        }
        .contentShape(Rectangle())
    }

    private func downloadPlaceholder(url: URL) {
        do { try syncSettings.requestDownload(url) }
        catch { library.errorMessage = L("请求下载失败：\(error.localizedDescription)") }
    }

    private func importTask(_ url: URL) {
        sharing.cancel()
        importOperation?.cancel()
        importOperation = Task {
            do {
                let task = try await library.readImportedTask(from: url)
                try Task.checkCancellation()
                if library.task(task.id) != nil { replacement = task } else { try library.save(task) }
            } catch is CancellationError { return }
            catch { library.errorMessage = error.localizedDescription }
        }
    }

    private func shareTask(_ task: ProcessingTask) {
        importOperation?.cancel()
        sharing.share({ try await IOSExportHelper.prepareTaskArchive(for: task) }) { library.errorMessage = $0 }
    }
}

private struct IOSTaskDetailView: View {
    let library: IOSTaskLibrary
    let taskID: UUID
    @State private var syncSettings = TaskSyncCoordinator.shared
    @State private var configuringTask = false
    @State private var showConflictSheet = false
    @State private var errorMessage: String?
    @State private var sharing = IOSExportHelper()
    @State private var changingCloudService = false
    @State private var selectedMediaID: UUID?

    #if DEBUG && targetEnvironment(simulator)
    init(library: IOSTaskLibrary, taskID: UUID) {
        self.library = library
        self.taskID = taskID
        if IOSPreviewScene.current == .proofreading {
            _selectedMediaID = State(initialValue: library.task(taskID)?.items.first?.id)
        }
    }
    #endif

    private var fileState: TaskSyncCoordinator.FileState? {
        library.storage.url(for: taskID).flatMap { syncSettings.fileStates[$0.standardizedFileURL] }
    }

    var body: some View {
        if let task = library.task(taskID) {
            List {
                if fileState == .conflict {
                    Section {
                        HStack(spacing: 12) {
                            Label(L("此任务存在云端冲突版本"), systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                            Spacer()
                            Button(L("解决冲突…")) { showConflictSheet = true }.buttonStyle(.borderless).disabled(library.queue.taskID == taskID)
                        }
                        .font(.subheadline)
                    }
                }
                if let error = library.queue.errorMessage(for: taskID) { Section { TaskFailureDisclosure(message: error, tint: .red) } }

                Section {
                    if task.items.isEmpty {
                        ContentUnavailableView(L("暂无媒体"), systemImage: "film.stack")
                    } else {
                        ForEach(task.items) { item in
                            TaskMediaRow(queue: library.queue, taskID: taskID, item: item, parameters: task.parameters,
                                         onOpen: { selectedMediaID = item.id }, onError: { errorMessage = $0 })
                        }
                    }
                } header: {
                    HStack(spacing: 8) {
                        Text(L("\(task.items.count) 媒体"))
                        if case .running = task.status { Text("·"); Text(L("\(task.completedCount) 完成")) }
                        Spacer()
                        if let state = fileState { SyncFileStatusBadge(state: state) }
                    }
                    .textCase(nil)
                }
            }
            .listStyle(.insetGrouped).contentMargins(.top, 12, for: .scrollContent)
            .navigationTitle(task.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if library.queue.taskID == taskID {
                        Button(L("取消处理"), systemImage: "stop.fill") {
                            do { try library.queue.cancel() } catch { errorMessage = error.localizedDescription }
                        }
                        .disabled(library.queue.isCancelling)
                    } else if task.items.contains(where: \.canResumeProcessing) {
                        Button(task.startedAt == nil ? L("开始处理任务") : L("继续未完成处理"), systemImage: "play.fill") {
                            do { try library.queue.start(taskID: taskID) } catch { errorMessage = error.localizedDescription }
                        }
                        .disabled(library.queue.taskID != nil)
                    }
                    Menu {
                        Button(L("分享任务文件 (.voxline)"), systemImage: "square.and.arrow.up") { shareTask(task) }
                        Divider()
                        if task.startedAt == nil {
                            Button(L("媒体管理与准备…"), systemImage: "film") { configuringTask = true }.disabled(library.queue.taskID == taskID)
                        }
                        Button(L("调整参数…"), systemImage: "slider.horizontal.3") { configuringTask = true }.disabled(library.queue.taskID == taskID)
                        if task.parameters.transcription.cloud != nil {
                            Button(L("更换转写服务…"), systemImage: "arrow.triangle.2.circlepath") { changingCloudService = true }.disabled(library.queue.taskID == taskID)
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuIndicator(.hidden)
                }
            }
            .navigationDestination(item: $selectedMediaID) { IOSMediaDetailView(library: library, taskID: taskID, mediaID: $0) }
            .sheet(item: $sharing.file) { ShareActivitySheet(file: $0) }
            .sheet(isPresented: $changingCloudService) {
                if let cloud = task.parameters.transcription.cloud {
                    ChangeCloudTranscriptionServiceSheet(currentCloud: cloud, task: task) { try library.save($0) }
                }
            }
            .sheet(isPresented: $configuringTask) {
                TaskConfigurationView(task: { library.task(taskID) ?? task }) { try library.save($0) }
            }
            .sheet(isPresented: $showConflictSheet) {
                TaskConflictResolutionSheet(taskID: taskID, draftTask: task) { syncSettings.refresh() }
            }
            .errorAlert(L("无法处理“\(task.title)”"), message: $errorMessage)
            .onDisappear { sharing.cancel() }
        } else {
            ContentUnavailableView(L("任务不存在"), systemImage: "tray")
        }
    }

    private func shareTask(_ task: ProcessingTask) {
        sharing.share({ try await IOSExportHelper.prepareTaskArchive(for: task) }) { errorMessage = $0 }
    }
}
#endif
