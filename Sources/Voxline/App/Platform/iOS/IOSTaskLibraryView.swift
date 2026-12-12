#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import VoxlineCore
import VoxlineWorkflow

struct IOSTaskLibraryView: View {
    @State private var library = IOSTaskLibrary.shared
    @State private var syncSettings = TaskSyncCoordinator.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var importing = false
    @State private var deletingTask: ProcessingTask?
    @State private var replacement: ProcessingTask?
    @State private var newTaskDraft: ProcessingTask?
    @State private var navigationPath = NavigationPath()
    @State private var sharingFile: TemporaryExportFile?
    @State private var conflictResolutionTaskID: UUID?
    @State private var fileOperation: Task<Void, Never>?

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                if library.storage.entries.isEmpty { emptyStateView } else { taskList }
            }
            .navigationTitle(L("任务"))
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: UUID.self) { IOSTaskDetailView(library: library, taskID: $0) }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Menu {
                        Button { newTaskDraft = ProcessingTask() } label: { Label(L("新建任务"), systemImage: "plus") }
                        Button { importing = true } label: { Label(L("导入任务文件…"), systemImage: "square.and.arrow.down") }
                    } label: {
                        Image(systemName: "plus.circle.fill").font(.title3).foregroundStyle(Color.voxlineAccent)
                    }
                    .menuIndicator(.hidden)
                }
            }
            .sheet(item: $newTaskDraft) { draft in
                TaskConfigurationView(task: { draft }) { prepared in
                    try library.save(prepared)
                    newTaskDraft = nil
                    navigationPath.append(prepared.id)
                }
            }
            .sheet(item: $sharingFile) { ShareActivitySheet(activityItems: [$0.url], retainedFile: $0) }
            .sheet(isPresented: Binding(get: { conflictResolutionTaskID != nil }, set: { if !$0 { conflictResolutionTaskID = nil } })) {
                if let taskID = conflictResolutionTaskID {
                    TaskConflictResolutionSheet(taskID: taskID) { syncSettings.refresh() }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.voxlineTask, .json]) { result in
                switch result {
                case .success(let url): importTask(url)
                case .failure(let error): library.errorMessage = error.localizedDescription
                }
            }
            .errorAlert(L("读取失败"), message: Binding(get: { library.errorMessage }, set: { library.errorMessage = $0 }))
            .task { await library.load() }
            .onDisappear { fileOperation?.cancel() }
            .onChange(of: scenePhase) { _, phase in library.handleScenePhaseChange(to: phase) }
            .onOpenURL { importTask($0) }
            .confirmationDialog(L("删除任务？"), isPresented: Binding(get: { deletingTask != nil }, set: { if !$0 { deletingTask = nil } }), titleVisibility: .visible) {
                Button(L("删除"), role: .destructive) {
                    guard let task = deletingTask else { return }
                    deletingTask = nil
                    Task {
                        do {
                            guard library.queue.taskID != task.id else { throw CheckpointError.workRunning }
                            try await library.storage.deleteAsync(taskID: task.id)
                        } catch { library.errorMessage = error.localizedDescription }
                    }
                }
                Button(L("取消"), role: .cancel) { deletingTask = nil }
            } message: { Text(L("将删除设备上的任务及其字幕，源媒体文件不受影响。")) }
            .alert(L("覆盖同名任务？"), isPresented: Binding(get: { replacement != nil }, set: { if !$0 { replacement = nil } })) {
                Button(L("取消"), role: .cancel) { replacement = nil }
                Button(L("覆盖"), role: .destructive) {
                    do { if let replacement { try library.save(replacement) }; replacement = nil }
                    catch { library.errorMessage = error.localizedDescription }
                }
            } message: { Text(L("已存在同 ID 任务，覆盖将替换已有校对成果。")) }
        }
    }

    private var emptyStateView: some View {
        ContentUnavailableView {
            Label(L("暂无任务"), systemImage: "waveform.badge.magnifyingglass")
        } actions: {
            HStack(spacing: 14) {
                Button { newTaskDraft = ProcessingTask() } label: { Label(L("新建任务"), systemImage: "plus").font(.headline).padding(.horizontal, 6) }
                    .buttonStyle(.borderedProminent)
                Button { importing = true } label: { Label(L("导入任务"), systemImage: "square.and.arrow.down") }.buttonStyle(.bordered)
            }
            .padding(.top, 4)
        }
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
                            Button(L("删除"), systemImage: "trash", role: .destructive) { deletingTask = task }.disabled(library.queue.taskID == task.id)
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
                            Button(L("删除任务"), systemImage: "trash", role: .destructive) { deletingTask = task }.disabled(library.queue.taskID == task.id)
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
        fileOperation?.cancel()
        fileOperation = Task {
            do {
                let task = try await library.readImportedTask(from: url)
                try Task.checkCancellation()
                if library.task(task.id) != nil { replacement = task } else { try library.save(task) }
            } catch is CancellationError { return }
            catch { library.errorMessage = error.localizedDescription }
        }
    }

    private func shareTask(_ task: ProcessingTask) {
        fileOperation?.cancel()
        fileOperation = Task {
            do {
                let file = try await IOSExportHelper.prepareTaskArchive(for: task)
                try Task.checkCancellation()
                sharingFile = file
            } catch is CancellationError { return }
            catch { library.errorMessage = error.localizedDescription }
        }
    }
}

private struct IOSTaskDetailView: View {
    let library: IOSTaskLibrary
    let taskID: UUID
    @State private var syncSettings = TaskSyncCoordinator.shared
    @State private var configuringTask = false
    @State private var showConflictSheet = false
    @State private var errorMessage: String?
    @State private var sharingFile: TemporaryExportFile?
    @State private var changingCloudService = false
    @State private var selectedMediaID: UUID?
    @State private var fileOperation: Task<Void, Never>?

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
                            IOSTaskMediaRow(library: library, taskID: taskID, item: item,
                                            hasTranslation: task.parameters.translation != nil,
                                            provider: task.parameters.transcription.provider,
                                            onOpen: { selectedMediaID = item.id }, onError: { errorMessage = $0 })
                                .contextMenu {
                                    if item.status.isRetryable && item.canResumeProcessing {
                                        Button(item.status.isTranslationPaused ? L("继续翻译") : L("重试"), systemImage: "arrow.clockwise") {
                                            do { try library.queue.start(taskID: task.id, mediaID: item.id) }
                                            catch { errorMessage = error.localizedDescription }
                                        }
                                        .disabled(library.queue.taskID != nil)
                                    }
                                    if library.queue.taskID == task.id, library.queue.isScheduled(mediaID: item.id) {
                                        Button(L("取消此媒体"), systemImage: "stop.circle") {
                                            do { try library.queue.cancel(mediaID: item.id) }
                                            catch { errorMessage = error.localizedDescription }
                                        }
                                        .disabled(library.queue.isCancelling && library.queue.mediaID == item.id)
                                    }
                                }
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
            .sheet(item: $sharingFile) { ShareActivitySheet(activityItems: [$0.url], retainedFile: $0) }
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
            .errorAlert(L("操作异常"), message: $errorMessage)
            .onDisappear { fileOperation?.cancel() }
        } else {
            ContentUnavailableView(L("任务不存在"), systemImage: "tray")
        }
    }

    private func shareTask(_ task: ProcessingTask) {
        fileOperation?.cancel()
        fileOperation = Task {
            do {
                let file = try await IOSExportHelper.prepareTaskArchive(for: task)
                try Task.checkCancellation()
                sharingFile = file
            } catch is CancellationError { return }
            catch { errorMessage = error.localizedDescription }
        }
    }
}

private struct IOSTaskMediaRow: View {
    let library: IOSTaskLibrary
    let taskID: UUID
    let item: TaskMediaItem
    let hasTranslation: Bool
    let provider: TranscriptionSettings.Provider
    let onOpen: () -> Void
    let onError: (String) -> Void
    @State private var showingDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button(action: onOpen) {
                    HStack(spacing: 12) {
                        Image(systemName: item.kind == .video ? "film" : "waveform").font(.body).foregroundStyle(.secondary).frame(width: 20)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.title).font(.body.weight(.semibold)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            if let media = item.media {
                                Text(TimecodeFormatter.formatDuration(milliseconds: media.durationMilliseconds)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            } else {
                                Text(L("未关联媒体")).font(.caption).foregroundStyle(.red)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        StatusSignal(mediaStatus: item.status)
                    }
                    .contentShape(Rectangle()).frame(minHeight: 44)
                }
                .buttonStyle(.plain).accessibilityHint(L("进入校对"))

                if item.status.isRetryable && item.canResumeProcessing {
                    iconAction(label: item.status.isTranslationPaused ? L("继续翻译") : L("重试"), systemImage: "arrow.clockwise",
                               disabled: library.queue.taskID != nil) {
                        do { try library.queue.start(taskID: taskID, mediaID: item.id) } catch { onError(error.localizedDescription) }
                    }
                }
                if library.queue.taskID == taskID, library.queue.isScheduled(mediaID: item.id) {
                    iconAction(label: L("取消此媒体"), systemImage: "xmark",
                               disabled: library.queue.isCancelling && library.queue.mediaID == item.id) {
                        do { try library.queue.cancel(mediaID: item.id) } catch { onError(error.localizedDescription) }
                    }
                }
                iconAction(label: L("媒体详情"), systemImage: "ellipsis", disabled: false) { showingDetails = true }
            }

            if library.queue.taskID == taskID, library.queue.mediaID == item.id {
                TaskQueueProgress(taskID: taskID, mediaID: item.id, queue: library.queue).padding(.leading, 32)
            }
            MediaFailureDisclosure(status: item.status)
        }
        .padding(.vertical, 4)
        .sheet(isPresented: $showingDetails) {
            NavigationStack {
                Form {
                    Section {
                        Text(item.title).textSelection(.enabled)
                        if let media = item.media {
                            LabeledContent(L("时长"), value: TimecodeFormatter.formatDuration(milliseconds: media.durationMilliseconds))
                            LabeledContent(L("音轨"), value: String(media.audioTrackID))
                        }
                        LabeledContent(L("字幕"), value: item.cues.count.formatted())
                    }
                    Section(L("处理阶段")) {
                        MediaProcessingStagesRows(item: item, hasTranslation: hasTranslation, provider: provider)
                    }
                }
                .navigationTitle(L("媒体详情")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L("完成")) { showingDetails = false } } }
            }
            .presentationDetents([.large]).presentationDragIndicator(.visible)
        }
    }

    private func iconAction(label: String, systemImage: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: systemImage).labelStyle(.iconOnly).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).disabled(disabled)
    }
}
#endif
