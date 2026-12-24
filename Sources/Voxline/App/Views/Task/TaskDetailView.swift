import SwiftUI
import VoxlineCore
import VoxlineWorkflow

#if os(macOS)
public struct TaskDetailView: View {
    let task: ProcessingTask
    let onOpen: (TaskMediaItem) -> Void

    @State private var keyboardSelection: UUID?
    @State private var queue = TaskProcessingQueue.shared
    @State private var syncSettings = TaskSyncCoordinator.shared
    @State private var showConflictSheet = false
    @State private var errorMessage: String?

    public init(task: ProcessingTask, onOpen: @escaping (TaskMediaItem) -> Void) {
        self.task = task
        self.onOpen = onOpen
    }

    private var fileState: TaskSyncCoordinator.FileState? {
        TaskLibrary.shared.url(for: task.id).flatMap { syncSettings.fileStates[$0.standardizedFileURL] }
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if fileState == .conflict {
                    HStack(spacing: 12) {
                        Label(L("此任务存在云端冲突版本"), systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        Spacer()
                        Button(L("解决冲突…")) { showConflictSheet = true }.disabled(queue.taskID == task.id)
                    }
                    .font(.callout)
                }
                if let error = queue.errorMessage(for: task.id) { TaskFailureDisclosure(message: error, tint: .red) }

                HStack(spacing: 12) {
                    Text(L("\(task.items.count) 媒体"))
                    if case .running = task.status { Text(L("\(task.completedCount) 完成")) }
                    if task.failedCount > 0 { Text(L("\(task.failedCount) 失败")).foregroundStyle(.red) }
                    Spacer()
                    if let state = fileState { SyncFileStatusBadge(state: state) }
                }
                .font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 4)

                if task.items.isEmpty {
                    ContentUnavailableView(L("暂无媒体"), systemImage: "film.stack").frame(maxWidth: .infinity).padding(.vertical, 36)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(task.items.enumerated()), id: \.element.id) { index, item in
                            TaskMediaRow(queue: queue, taskID: task.id, item: item, parameters: task.parameters,
                                         onOpen: { onOpen(item) }, onError: { errorMessage = $0 })
                            .background(keyboardSelection == item.id ? Color.voxlineActiveCueBackground : .clear)
                            .id(item.id)
                            if index < task.items.count - 1 { Divider().padding(.leading, 52).padding(.trailing, 12) }
                        }
                    }
                    .padding(4).nativeControlSurface(cornerRadius: 14)
                }
            }
            .frame(maxWidth: 960).padding(.horizontal, 28).padding(.vertical, 24).frame(maxWidth: .infinity)
        }
        .modifier(TaskListNavigation(rows: task.items, selection: $keyboardSelection, open: onOpen))
        .sheet(isPresented: $showConflictSheet) {
            TaskConflictResolutionSheet(taskID: task.id, draftTask: task) { syncSettings.refresh() }
        }
        .errorAlert(L("无法处理“\(task.title)”"), message: $errorMessage)
    }
}
#endif

struct TaskMediaRow: View {
    let queue: TaskProcessingQueue
    let taskID: UUID
    let item: TaskMediaItem
    let parameters: TaskParameters
    let onOpen: () -> Void
    let onError: (String) -> Void
    @State private var showingDetails = false

    #if os(macOS)
    private let buttonSize: CGFloat = 28
    private let missingMedia = L("未关联文件")
    private let cancelLabel = L("取消处理")
    private var canRetry: Bool { item.status.isRetryable }
    #else
    private let buttonSize: CGFloat = 44
    private let missingMedia = L("未关联媒体")
    private let cancelLabel = L("取消此媒体")
    private var canRetry: Bool { item.status.isRetryable && item.canResumeProcessing }
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button(action: onOpen) {
                    HStack(spacing: 12) {
                        IconBadge(systemName: item.kind == .video ? "film" : "waveform", tint: .secondary, size: 28, cornerRadius: 7)
                        VStack(alignment: .leading, spacing: 4) {
                            #if os(macOS)
                            Text(item.title).font(.system(size: 14, weight: .semibold)).lineLimit(1).help(item.title)
                            #else
                            Text(item.title).font(.body.weight(.semibold)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            #endif
                            if let media = item.media {
                                Text(TimecodeFormatter.formatDuration(milliseconds: media.durationMilliseconds))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            } else {
                                Text(missingMedia).font(.caption).foregroundStyle(.red)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        StatusSignal(mediaStatus: item.status)
                    }
                    .frame(minHeight: buttonSize).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityElement(children: .combine)
                .accessibilityLabel(item.title).accessibilityValue(item.status.label).accessibilityHint(L("进入校对"))

                processingActions(menu: false)
                action(L("媒体详情"), icon: "ellipsis", menu: false) { showingDetails = true }
                    #if os(macOS)
                    .popover(isPresented: $showingDetails) {
                        VStack(alignment: .leading, spacing: 14) {
                            Text(item.title).font(.headline).textSelection(.enabled)
                            if let media = item.media { Text(L("音轨 \(media.audioTrackID)")) }
                            Text(L("\(item.cues.count) 句字幕"))
                            Divider()
                            Text(L("处理阶段")).font(.subheadline.weight(.medium))
                            stages
                        }
                        .font(.callout).padding(20).frame(width: 360, alignment: .leading)
                    }
                    #endif
            }
            #if os(macOS)
            .padding(.horizontal, 12).padding(.vertical, 14).hoverSurface(cornerRadius: 8)
            #endif
            if queue.taskID == taskID, queue.mediaID == item.id {
                TaskQueueProgress(taskID: taskID, mediaID: item.id, queue: queue)
                    #if os(macOS)
                    .padding(.leading, 52).padding(.trailing, 12).padding(.bottom, 12)
                    #else
                    .padding(.leading, 40).padding(.top, 8)
                    #endif
            }
            MediaFailureDisclosure(item: item)
                #if os(macOS)
                .padding(.horizontal, 12).padding(.bottom, 10)
                #endif
        }
        #if os(iOS)
        .padding(.vertical, 4)
        .contextMenu { processingActions(menu: true) }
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
                    Section(L("处理阶段")) { stages }
                }
                .navigationTitle(L("媒体详情")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L("完成")) { showingDetails = false } } }
            }
            .presentationDetents([.large]).presentationDragIndicator(.visible)
        }
        #endif
    }

    private var stages: some View {
        MediaProcessingStagesRows(item: item, hasTranslation: parameters.translation != nil, provider: parameters.transcription.provider)
    }

    @ViewBuilder private func processingActions(menu: Bool) -> some View {
        if canRetry {
            action(item.status.isTranslationPaused ? L("继续翻译") : L("重试"), icon: "arrow.clockwise", menu: menu) {
                do { try queue.start(taskID: taskID, mediaID: item.id) } catch { onError(error.localizedDescription) }
            }.disabled(queue.taskID != nil)
        }
        if queue.taskID == taskID, queue.isScheduled(mediaID: item.id) {
            action(cancelLabel, icon: menu ? "stop.circle" : "xmark", menu: menu) {
                do { try queue.cancel(mediaID: item.id) } catch { onError(error.localizedDescription) }
            }.disabled(queue.isCancelling && queue.mediaID == item.id)
        }
    }

    @ViewBuilder private func action(_ label: String, icon: String, menu: Bool, perform: @escaping () -> Void) -> some View {
        if menu { Button(label, systemImage: icon, action: perform) }
        else {
            Button(action: perform) {
                Label(label, systemImage: icon).labelStyle(.iconOnly).frame(width: buttonSize, height: buttonSize).contentShape(Rectangle())
            }
            #if os(macOS)
            .buttonStyle(.plain).foregroundStyle(.secondary).help(label)
            #else
            .buttonStyle(.borderless)
            #endif
        }
    }
}
