import SwiftUI
import VoxlineCore
import VoxlineWhisperKit

public enum StatusSignalKind: Equatable, Sendable {
    case ready, waiting, notDownloaded, running, paused, needsTranslation, cancelled, failed

    public var tintColor: Color {
        switch self {
        case .ready: .green
        case .waiting, .notDownloaded, .cancelled: .secondary
        case .running: .blue
        case .paused, .needsTranslation: .orange
        case .failed: .red
        }
    }

    public var defaultLabel: String {
        switch self {
        case .ready: L("已就绪")
        case .waiting: L("等待中")
        case .notDownloaded: L("未下载")
        case .running: L("处理中")
        case .paused: L("已暂停")
        case .needsTranslation: L("待翻译")
        case .cancelled: L("已取消")
        case .failed: L("失败")
        }
    }

    public init(taskStatus: ProcessingTaskStatus) {
        switch taskStatus {
        case .completed: self = .ready
        case .draft, .queued: self = .waiting
        case .running: self = .running
        case .needsTranslation: self = .needsTranslation
        case .interrupted, .translationPaused: self = .paused
        case .cancelled: self = .cancelled
        case .partiallyFailed, .failed: self = .failed
        }
    }

    public init(mediaStatus: TaskMediaStatus) {
        switch mediaStatus {
        case .completed: self = .ready
        case .pending: self = .waiting
        case .running: self = .running
        case .needsTranslation: self = .needsTranslation
        case .interrupted, .translationPaused: self = .paused
        case .cancelled: self = .cancelled
        case .failed: self = .failed
        }
    }

    public init(modelStatus: ModelStatus) {
        switch modelStatus {
        case .ready: self = .ready
        case .notDownloaded: self = .notDownloaded
        case .downloading, .checking, .cancelling: self = .running
        case .cancelled: self = .cancelled
        case .failed, .corrupted: self = .failed
        }
    }

    public init(stepState: ProcessingStepState) {
        switch stepState {
        case .completed: self = .ready
        case .inProgress: self = .running
        case .waiting: self = .waiting
        case .paused: self = .paused
        case .failed: self = .failed
        case .cancelled: self = .cancelled
        }
    }
}

public struct StatusSignal: View {
    public let kind: StatusSignalKind
    public let accessibilityLabelText: String?
    public let helpText: String?
    private var plain = false

    public init(kind: StatusSignalKind, accessibilityLabel: String? = nil, help: String? = nil) {
        self.kind = kind
        self.accessibilityLabelText = accessibilityLabel
        self.helpText = help
    }

    // Task and media rows stay icon-only without status text capsules or circular backdrops; VoiceOver keeps the full label.
    public init(taskStatus: ProcessingTaskStatus) {
        self.init(kind: .init(taskStatus: taskStatus), accessibilityLabel: taskStatus.label)
        self.plain = true
    }
    public init(mediaStatus: TaskMediaStatus) {
        self.init(kind: .init(mediaStatus: mediaStatus), accessibilityLabel: mediaStatus.label)
        self.plain = true
    }
    public init(modelStatus: ModelStatus) { self.init(kind: .init(modelStatus: modelStatus), accessibilityLabel: modelStatus.label) }

    public var body: some View {
        ZStack {
            if !plain {
                Circle().fill(kind.tintColor.opacity(0.12))
                Circle().strokeBorder(kind.tintColor.opacity(0.24), lineWidth: 0.8)
            }
            iconView.foregroundStyle(kind.tintColor).tint(kind.tintColor)
        }
        .frame(width: 20, height: 20)
        .help(helpText ?? accessibilityLabelText ?? kind.defaultLabel)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabelText ?? kind.defaultLabel)
    }

    @ViewBuilder
    private var iconView: some View {
        let size: CGFloat = plain ? 12 : 8.5
        switch kind {
        case .ready: Image(systemName: "checkmark").font(.system(size: size, weight: .bold))
        case .waiting: Image(systemName: "clock").font(.system(size: size, weight: .semibold))
        case .notDownloaded: Image(systemName: "arrow.down").font(.system(size: size, weight: .semibold))
        case .running: ProgressView().controlSize(.mini)
        case .paused: Image(systemName: "pause.fill").font(.system(size: size - 1, weight: .bold))
        case .needsTranslation: Image(systemName: "character.bubble").font(.system(size: size, weight: .semibold))
        case .cancelled: Image(systemName: "nosign").font(.system(size: size, weight: .bold))
        case .failed: Image(systemName: "xmark").font(.system(size: size, weight: .bold))
        }
    }
}
