import SwiftUI
import VoxlineCore
import VoxlineWorkflow

public struct TaskConflictResolutionSheet: View {
    public let taskID: UUID
    public var draftTask: ProcessingTask?
    public var onResolved: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    @State private var versions: [SharedTaskDocuments.Version] = []
    @State private var selectedVersionID: UUID?
    @State private var expandedVersionID: UUID?
    @State private var errorMessage: String?
    @State private var noticeMessage: String?
    @State private var isResolving = false

    public init(taskID: UUID, draftTask: ProcessingTask? = nil, onResolved: (() -> Void)? = nil) {
        self.taskID = taskID
        self.draftTask = draftTask
        self.onResolved = onResolved
    }

    private var library: TaskLibrary {
        #if os(macOS)
        TaskLibrary.shared
        #else
        IOSTaskLibrary.shared.storage
        #endif
    }

    private var isTaskBusy: Bool { library.protectedTaskID == taskID }

    public var body: some View {
        ModalSheetScaffold(
            title: L("解决版本冲突"),
            subtitle: L("未选版本另存副本。"),
            icon: "exclamationmark.triangle.fill",
            width: 560,
            minHeight: 480
        ) {
            VStack(spacing: 0) {
                if let error = errorMessage { InlineBanner(error, tone: .error).padding(.horizontal, 16).padding(.top, 8) }
                if let notice = noticeMessage { InlineBanner(notice, tone: .accent, icon: "checkmark.circle.fill").padding(.horizontal, 16).padding(.top, 8) }
                if isTaskBusy { InlineBanner(L("任务正在处理中，暂时无法替换版本。"), tone: .warning, icon: "lock.fill").padding(.horizontal, 16).padding(.top, 8) }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if versions.isEmpty && errorMessage == nil {
                            ProgressView(L("正在读取冲突版本…")).frame(maxWidth: .infinity).padding(.vertical, 40)
                        } else {
                            ForEach(versions) { versionCard($0) }
                        }
                    }
                    .padding(20)
                }
            }
        } footerLeading: {
            #if os(iOS)
            Button(L("关闭")) { dismiss() }.disabled(isResolving)
            #else
            if let draft = draftTask {
                Button(L("草稿另存为副本")) { saveRecoveryCopy(draft) }.buttonStyle(.bordered).disabled(isResolving)
            }
            #endif
        } footerTrailing: {
            #if os(macOS)
            Button(L("关闭")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(isResolving)
            #else
            if let draft = draftTask {
                Button(L("存副本")) { saveRecoveryCopy(draft) }.disabled(isResolving)
            }
            #endif
            Button(L("保留选定版本"), action: keepSelectedVersion)
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(isResolving || isTaskBusy || selectedVersionID == nil)
        }
        .task { await loadVersions() }
    }

    private func versionCard(_ version: SharedTaskDocuments.Version) -> some View {
        let isSelected = selectedVersionID == version.id
        let isExpanded = expandedVersionID == version.id
        let titleText: String = switch version.origin {
        case .localRecovery: L("本地未上传版本")
        case .shared: L("云端当前版本")
        case .conflict: L("云端冲突版本")
        }
        let badgeText: String = switch version.origin {
        case .localRecovery: L("本地")
        case .shared: L("云端")
        case .conflict: L("冲突副本")
        }
        let badgeColor: Color = version.origin == .conflict ? .orange : .blue
        let cuesCount = version.task.items.reduce(0) { $0 + $1.cues.count }

        return HStack(alignment: .top, spacing: 12) {
            Button { selectedVersionID = version.id } label: {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.title3).foregroundStyle(isSelected ? Color.voxlineAccent : Color.secondary)
            }
            .buttonStyle(.plain).padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(titleText).font(.headline)
                    Text(badgeText)
                        .font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(badgeColor.opacity(0.12), in: .capsule).foregroundStyle(badgeColor)
                    Spacer()
                    if let modified = version.modifiedAt {
                        Text(modified.formatted(date: .abbreviated, time: .standard)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let device = version.deviceName {
                    Text(L("保存设备：\(device)")).font(.caption).foregroundStyle(.secondary)
                }
                Text(L("标题：\(version.task.title)") + " • " + L("\(version.task.items.count) 个媒体") + " • " + L("\(cuesCount) 句字幕"))
                    .font(.caption2).foregroundStyle(.secondary)

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { expandedVersionID = isExpanded ? nil : version.id }
                } label: {
                    Label(isExpanded ? L("收起媒体详情") : L("预览包含的媒体与字幕"), systemImage: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption).foregroundStyle(Color.voxlineAccent)
                }
                .buttonStyle(.plain).padding(.top, 2)

                if isExpanded {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(version.task.items) { item in
                            HStack {
                                Image(systemName: item.kind == .video ? "film" : "waveform").font(.caption2)
                                Text(item.title).font(.caption).lineLimit(1)
                                Spacer()
                                Text(L("\(item.cues.count) 句")).font(.caption2).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Color.secondary.opacity(0.06), in: .rect(cornerRadius: 6))
                        }
                    }
                    .padding(.top, 4)
                    if let other = versions.first(where: { $0.origin == .shared && $0.id != version.id })
                        ?? versions.first(where: { $0.id != version.id }) {
                        SubtitleChanges(reference: other, version: version)
                    }
                }
            }
        }
        .padding(14)
        .nativeControlSurface()
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(isSelected ? Color.voxlineAccent : .clear, lineWidth: 2))
    }

    private func loadVersions() async {
        errorMessage = nil
        do {
            versions = try await library.conflictVersionsAsync(taskID: taskID)
            let failures = library.sharedDocuments?.versionReadErrors ?? []
            errorMessage = failures.isEmpty ? nil : failures.joined(separator: "\n")
            if selectedVersionID == nil {
                selectedVersionID = versions.first(where: { $0.origin == .localRecovery })?.id ?? versions.first?.id
            }
        } catch { errorMessage = error.localizedDescription }
    }

    private func keepSelectedVersion() {
        guard let versionID = selectedVersionID else { return }
        guard !isTaskBusy else { errorMessage = L("任务正在执行，无法替换版本。"); return }
        isResolving = true
        errorMessage = nil
        Task {
            defer { isResolving = false }
            do {
                try await library.keepConflictVersionAsync(versionID, taskID: taskID)
                onResolved?()
                dismiss()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func saveRecoveryCopy(_ draft: ProcessingTask) {
        do {
            let copy = try library.saveRecoveryCopy(draft)
            noticeMessage = L("已将草稿另存为独立副本：“\(copy.title)”")
        } catch {
            errorMessage = L("另存副本失败：\(error.localizedDescription)")
        }
    }
}

private struct SubtitleChanges: View {
    let reference: SharedTaskDocuments.Version
    let version: SharedTaskDocuments.Version

    var body: some View {
        let old = reference.task.items.flatMap(\.cues)
        let new = version.task.items.flatMap(\.cues)
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let after = Set(new.map(\.id))
        let changed = new.filter { cue in
            guard let original = before[cue.id] else { return false }
            return original.sourceText != cue.sourceText || original.translation != cue.translation
                || original.startMilliseconds != cue.startMilliseconds || original.endMilliseconds != cue.endMilliseconds
        }
        let added = after.subtracting(before.keys).count
        let removed = Set(before.keys).subtracting(after).count
        VStack(alignment: .leading, spacing: 4) {
            Text(reference.origin == .shared ? L("与云端当前版本相比") : L("与另一版本相比"))
                .fontWeight(.medium)
            Text(L("新增 \(added) 句，删除 \(removed) 句，修改 \(changed.count) 句"))
            ForEach(changed.prefix(3)) { cue in
                if let original = before[cue.id] {
                    Divider()
                    if original.sourceText != cue.sourceText {
                        Text(original.sourceText).strikethrough().foregroundStyle(.secondary)
                        Text(cue.sourceText)
                    }
                    if original.translation != cue.translation {
                        if case .succeeded(let text, _) = original.translation { Text(text).strikethrough().foregroundStyle(.secondary) }
                        if case .succeeded(let text, _) = cue.translation { Text(text) }
                    }
                    if original.startMilliseconds != cue.startMilliseconds || original.endMilliseconds != cue.endMilliseconds {
                        Text(L("时间轴已调整")).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .font(.caption).textSelection(.enabled)
    }
}
