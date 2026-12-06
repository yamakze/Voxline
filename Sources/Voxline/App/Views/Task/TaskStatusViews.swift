import SwiftUI
import VoxlineCore
import VoxlineWorkflow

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
        HStack(spacing: 4) {
            Image(systemName: icon)
            Text(label)
        }
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(color.opacity(0.12), in: .capsule)
        #if os(macOS)
        .overlay(Capsule().strokeBorder(color.opacity(0.25), lineWidth: 0.8))
        #endif
        .foregroundStyle(color)
    }

    private var presentation: (String, String, Color) {
        switch state {
        case .available: ("doc", L("可用"), .secondary)
        case .waitingForUpload: ("arrow.up.circle", L("等待上传"), .secondary)
        case .uploading: ("arrow.up.circle.fill", L("上传中"), .blue)
        case .notDownloaded: ("icloud.and.arrow.down", L("云端占位"), .orange)
        case .downloading: ("arrow.down.circle.fill", L("下载中"), .blue)
        case .synced: ("checkmark.icloud.fill", L("已同步"), .green)
        case .conflict: ("exclamationmark.triangle.fill", L("版本冲突"), .orange)
        case .failed(let reason): ("xmark.octagon.fill", L("同步失败：\(reason)"), .red)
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

struct MediaFailureDisclosure: View {
    let status: TaskMediaStatus
    var body: some View {
        switch status {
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
            LabeledContent(provider == .whisperKit ? L("本地转写") : L("云端转写")) {
                StatusSignal(kind: .init(stepState: item.transcriptionState))
            }
        }
        if hasTranslation {
            LabeledContent(L("字幕翻译")) { StatusSignal(kind: .init(stepState: item.translationState)) }
        }
    }
}
