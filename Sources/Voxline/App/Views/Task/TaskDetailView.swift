#if os(macOS)
import SwiftUI
import VoxlineCore
import VoxlineWorkflow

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
                            TaskMediaRow(
                                taskID: task.id, item: item, hasTranslation: task.parameters.translation != nil,
                                provider: task.parameters.transcription.provider,
                                onOpen: { onOpen(item) }, onError: { errorMessage = $0 }
                            )
                            .background(keyboardSelection == item.id ? Color.voxlineActiveCueBackground : .clear)
                            .id(item.id)
                            if index < task.items.count - 1 { Divider().padding(.leading, 44).padding(.trailing, 12) }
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

private struct TaskMediaRow: View {
    let taskID: UUID
    let item: TaskMediaItem
    let hasTranslation: Bool
    let provider: TranscriptionSettings.Provider
    let onOpen: () -> Void
    let onError: (String) -> Void
    @State private var queue = TaskProcessingQueue.shared
    @State private var showingDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button(action: onOpen) {
                    HStack(spacing: 12) {
                        Image(systemName: item.kind == .video ? "film" : "waveform")
                            .font(.system(size: 16)).foregroundStyle(.secondary).frame(width: 20)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(.primary).lineLimit(1).help(item.title)
                            if let media = item.media {
                                Text(TimecodeFormatter.formatDuration(milliseconds: media.durationMilliseconds)).monospacedDigit()
                            } else {
                                Text(L("未关联文件")).foregroundStyle(.red)
                            }
                        }
                        .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        StatusSignal(mediaStatus: item.status)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(item.title).accessibilityValue(item.status.label).accessibilityHint(L("进入校对"))

                if item.status.isRetryable {
                    let retryLabel = item.status.isTranslationPaused ? L("继续翻译") : L("重试")
                    Button {
                        do { try queue.start(taskID: taskID, mediaID: item.id) } catch { onError(error.localizedDescription) }
                    } label: { Image(systemName: "arrow.clockwise").frame(width: 28, height: 28) }
                    .help(retryLabel).accessibilityLabel(retryLabel).disabled(queue.taskID != nil)
                }
                if queue.taskID == taskID, queue.isScheduled(mediaID: item.id) {
                    Button {
                        do { try queue.cancel(mediaID: item.id) } catch { onError(error.localizedDescription) }
                    } label: { Image(systemName: "xmark").frame(width: 28, height: 28) }
                    .help(L("取消处理")).accessibilityLabel(L("取消处理"))
                    .disabled(queue.isCancelling && queue.mediaID == item.id)
                }
                Button { showingDetails = true } label: { Image(systemName: "ellipsis").frame(width: 28, height: 28) }
                    .help(L("媒体详情")).accessibilityLabel(L("媒体详情"))
                    .popover(isPresented: $showingDetails) {
                        VStack(alignment: .leading, spacing: 14) {
                            Text(item.title).font(.headline).textSelection(.enabled)
                            if let media = item.media { Text(L("音轨 \(media.audioTrackID)")) }
                            Text(L("\(item.cues.count) 句字幕"))
                            Divider()
                            Text(L("处理阶段")).font(.subheadline.weight(.medium))
                            MediaProcessingStagesRows(item: item, hasTranslation: hasTranslation, provider: provider)
                        }
                        .font(.callout).padding(20).frame(width: 360, alignment: .leading)
                    }
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.vertical, 14)
            .hoverSurface(cornerRadius: 8)

            if queue.taskID == taskID, queue.mediaID == item.id {
                TaskQueueProgress(taskID: taskID, mediaID: item.id, queue: queue)
                    .padding(.leading, 44).padding(.trailing, 12).padding(.bottom, 12)
            }
            MediaFailureDisclosure(item: item).padding(.horizontal, 12).padding(.bottom, 10)
        }
    }
}
#endif
