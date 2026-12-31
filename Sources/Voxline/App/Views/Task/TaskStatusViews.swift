import SwiftUI
import VoxlineCore
import VoxlineWorkflow
import VoxlineMedia

struct TaskSummary: View {
    let task: ProcessingTask
    let status: ProcessingTaskStatus

    var body: some View {
        HStack(spacing: 8) {
            Text(L("\(task.items.count) 媒体"))
            if case .running = status {
                Text("·")
                Text(L("\(task.completedCount) 完成"))
            } else if let started = task.startedAt {
                Text("·")
                Text(started.formatted(.dateTime.month(.abbreviated).day()))
                    #if os(macOS)
                    .help(started.formatted(date: .complete, time: .shortened))
                    #endif
            }
        }
    }
}

public struct MediaStatusBadge: View {
    public let status: TaskMediaStatus
    public init(status: TaskMediaStatus) { self.status = status }

    public var body: some View {
        HStack(spacing: 6) {
            StatusSignal(mediaStatus: status)
            if case .running(let stage) = status {
                Text(stage.label).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

public struct SyncFileStatusBadge: View {
    public let state: TaskSyncCoordinator.FileState
    public init(state: TaskSyncCoordinator.FileState) { self.state = state }

    public var body: some View {
        let (icon, label, color) = presentation
        switch state {
        case .failed, .conflict:
            Label(label, systemImage: icon).font(.caption).foregroundStyle(color)
        default:
            Image(systemName: icon).foregroundStyle(color).accessibilityLabel(label).help(label)
        }
    }

    private var presentation: (String, String, Color) {
        switch state {
        case .available: ("doc", L("可用"), .secondary)
        case .waitingForUpload: ("arrow.up.circle", L("等待上传"), .secondary)
        case .uploading: ("arrow.up.circle.fill", L("上传中"), .blue)
        case .notDownloaded: ("icloud.and.arrow.down", L("仅云端"), .secondary)
        case .downloading: ("arrow.down.circle.fill", L("下载中"), .blue)
        case .synced: ("checkmark.icloud.fill", L("已同步"), .green)
        case .conflict: ("exclamationmark.triangle.fill", L("版本冲突"), .orange)
        case .failed(let reason): ("xmark.octagon.fill", L("同步失败：\(reason)"), .red)
        }
    }
}

extension TaskSyncCoordinator.FileState {
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

struct TaskEntryNotice: View {
    let entry: TaskLibrary.Entry
    let state: TaskSyncCoordinator.FileState?

    var body: some View {
        if let state, state.isFailure {
            SyncFileStatusBadge(state: state)
        } else if entry.failure == .downloadRequired || state == .notDownloaded {
            Text(L("云端任务尚未下载完整内容与字幕。")).font(.caption2).foregroundStyle(.secondary)
        } else if let problem = entry.error {
            Text(problem).font(.caption2).foregroundStyle(.red).textSelection(.enabled)
            #if os(iOS)
            if let url = entry.url { ShareLink(item: url) }
            #endif
        }
    }
}

struct CloudTaskAction: View {
    let entry: TaskLibrary.Entry
    let state: TaskSyncCoordinator.FileState?
    let download: (URL) -> Void

    var body: some View {
        if state == .downloading {
            ProgressView().controlSize(.small).accessibilityLabel(L("下载中…"))
        } else if entry.failure == .downloadRequired || state == .notDownloaded, let url = entry.url {
            DownloadButton(title: entry.title, cloud: true, retry: state?.isFailure == true) { download(url) }
        }
    }
}

struct TaskQueueProgress: View {
    let taskID: UUID
    let mediaID: UUID
    let queue: TaskProcessingQueue

    var body: some View {
        if queue.taskID == taskID, queue.mediaID == mediaID {
            VStack(alignment: .leading, spacing: 4) {
                Text(queue.isCancelling ? L("正在取消，等待当前操作结束") : queue.progressText ?? L("处理中"))
                    .foregroundStyle(.tint)
                if let wait = queue.translationRetryWait, !queue.isCancelling {
                    TimelineView(.periodic(from: .now, by: 1)) { Text(wait.label(at: $0.date)).monospacedDigit() }
                }
                if let fraction = queue.extractionFraction { ProgressView(value: fraction).frame(maxWidth: 180) }
            }
            .font(.caption)
            .accessibilityElement(children: .combine)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct TaskFailureDisclosure: View {
    let message: String
    let tint: Color

    var body: some View {
        DisclosureGroup {
            Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
        } label: {
            Label { Text(message).lineLimit(1) } icon: { Image(systemName: "exclamationmark.circle").foregroundStyle(tint) }
                .font(.callout)
        }
        .tint(tint)
    }
}

private extension TranscriptionChunkCheckpoint {
    var timeRange: String {
        let start = range.sourceStartMilliseconds
        return TimecodeFormatter.formatTimestamp(milliseconds: start) + " – " +
            TimecodeFormatter.formatTimestamp(milliseconds: start + range.durationMilliseconds)
    }
}

struct TranscriptionRecoveryMenu: View {
    let taskID: UUID
    let item: TaskMediaItem
    let queue: TaskProcessingQueue
    let playback: MediaPlaybackController
    let session: ProofreadingSession
    @State private var pendingSkip: TranscriptionChunkCheckpoint?

    var body: some View {
        let ranges = item.checkpoint?.chunks.filter {
            if case .failed = $0.state { return true }
            return $0.isSkipped
        } ?? []
        if item.needsContextBrief, item.hasSourceSubtitles, case .failed = item.status {
            Menu {
                Button(L("重试生成简报")) {
                    do { try queue.start(taskID: taskID, mediaID: item.id) }
                    catch { session.errorMessage = error.localizedDescription }
                }
                Button(L("跳过简报并继续翻译")) {
                    do { try queue.skipBrief(taskID: taskID, mediaID: item.id) }
                    catch { session.errorMessage = error.localizedDescription }
                }
            } label: { Label(L("简报生成失败"), systemImage: "exclamationmark.bookmark") }
            .disabled(queue.taskID != nil)
        }
        if !ranges.isEmpty {
            Menu {
                ForEach(ranges) { chunk in
                    Section(chunk.timeRange) {
                        Button(L("定位到片段"), systemImage: "scope") {
                            playback.seek(toMilliseconds: chunk.range.sourceStartMilliseconds)
                        }.disabled(!playback.isReady)
                        Button(L("重新识别此片段"), systemImage: "arrow.clockwise") {
                            do { try queue.retryTranscription(taskID: taskID, mediaID: item.id, chunk: chunk) }
                            catch { session.errorMessage = error.localizedDescription }
                        }.disabled(queue.taskID != nil || session.editingSnapshot != nil)
                        if !chunk.isSkipped {
                            Button(L("跳过此片段"), systemImage: "forward.end", role: .destructive) { pendingSkip = chunk }
                                .disabled(queue.taskID != nil || session.editingSnapshot != nil)
                        }
                    }
                }
            } label: { Label(L("转写缺失片段"), systemImage: "exclamationmark.triangle") }
            .help(L("转写缺失片段"))
            .alert(L("跳过此片段？"), isPresented: Binding(get: { pendingSkip != nil }, set: { if !$0 { pendingSkip = nil } }),
                   presenting: pendingSkip) { chunk in
                Button(L("跳过并继续"), role: .destructive) {
                    do { try queue.skipTranscription(taskID: taskID, mediaID: item.id, chunk: chunk) }
                    catch { session.errorMessage = error.localizedDescription }
                }
                Button(L("取消"), role: .cancel) {}
            } message: { chunk in
                Text(chunk.timeRange + "\n" + L("此范围将缺少转写字幕。任务会保留缺失标记，之后可重新识别。"))
            }
        }
    }
}

struct MediaFailureDisclosure: View {
    let item: TaskMediaItem
    var body: some View {
        ForEach(item.checkpoint?.chunks.filter(\.isSkipped) ?? []) { chunk in
            Label(L("已跳过转写") + " · " + chunk.timeRange, systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
        }
        switch item.status {
        case .failed(let reason): TaskFailureDisclosure(message: reason, tint: .red)
        case .translationPaused(let reason): TaskFailureDisclosure(message: L("翻译暂停：\(reason)"), tint: .orange)
        default: EmptyView()
        }
    }
}

struct MediaProcessingStagesRows: View {
    let item: TaskMediaItem
    let hasTranslation: Bool
    let provider: TranscriptionSettings.Provider

    var body: some View {
        if item.importedSubtitleOrigin != nil {
            LabeledContent(L("导入原文")) { StatusSignal(kind: .init(stepState: .completed)) }
        } else {
            LabeledContent(L("提取音频")) { StatusSignal(kind: .init(stepState: item.extractionState)) }
            LabeledContent(provider == .openAICompatible ? L("云端转写") : L("本地转写")) {
                StatusSignal(kind: .init(stepState: item.transcriptionState))
            }
        }
        if hasTranslation {
            LabeledContent(L("字幕翻译")) { StatusSignal(kind: .init(stepState: item.translationState)) }
        }
    }
}
