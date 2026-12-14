import SwiftUI
import UniformTypeIdentifiers
import VoxlineCore
import VoxlineMedia

public struct SubtitleImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var session: SubtitleImportSession
    @State private var showFilePicker = false
    @State private var selectedFile: SelectedSubtitleFile?
    @State private var errorMessage: String?
    @State private var selectingAssignment: AssignmentTargetSelection?

    private struct AssignmentTargetSelection: Identifiable { let id: UUID }
    private struct SelectedSubtitleFile: Identifiable { let id = UUID(); let url: URL }

    private let onCommitOriginal: ((SubtitleImportSelection, Bool, TaskMediaItem) throws -> Void)?
    private let onCommitTranslation: (([SubtitleTranslationAssignment], Bool, TaskMediaItem) throws -> Void)?
    private let resumingUnmatched: Bool

    public init(item: TaskMediaItem, onCommit: @escaping (SubtitleImportSelection, Bool, TaskMediaItem) throws -> Void) {
        _session = State(initialValue: SubtitleImportSession(item: item, role: .original))
        onCommitOriginal = onCommit; onCommitTranslation = nil; resumingUnmatched = false
    }

    public init(item: TaskMediaItem, onCommit: @escaping ([SubtitleTranslationAssignment], Bool, TaskMediaItem) throws -> Void) {
        _session = State(initialValue: SubtitleImportSession(item: item, role: .translation))
        onCommitOriginal = nil; onCommitTranslation = onCommit; resumingUnmatched = false
    }

    public init(resumingItem: TaskMediaItem, onCommit: @escaping ([SubtitleTranslationAssignment], Bool, TaskMediaItem) throws -> Void) {
        _session = State(initialValue: SubtitleImportSession(item: resumingItem, role: .translation, resumingUnmatched: true))
        onCommitOriginal = nil; onCommitTranslation = onCommit; resumingUnmatched = true
    }

    private var navigationTitleText: String {
        if resumingUnmatched { return L("继续匹配译文字幕") }
        return session.role == .original ? L("导入原文字幕") : L("导入译文字幕")
    }

    private var canCommit: Bool {
        guard !session.isReading else { return false }
        return session.role == .original ? (!session.entries.isEmpty && session.origin != nil) : !session.assignments.isEmpty
    }

    private var combinedErrorBinding: Binding<String?> {
        Binding(
            get: { errorMessage ?? session.errorMessage },
            set: { if $0 == nil { errorMessage = nil; session.errorMessage = nil } }
        )
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if session.isReading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text(L("正在解析字幕内容…")).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if session.origin == nil && !resumingUnmatched {
                    emptyFileSelectionView
                } else {
                    fileHeaderBar
                    Divider()
                    if session.role == .original { originalEntriesPreview } else { translationAssignmentsPreview }
                }
            }
            .navigationTitle(navigationTitleText)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction).accessibilityLabel(L("取消导入"))
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("完成")) { saveImportedSubtitles(replacingExisting: true) }
                        .keyboardShortcut(.defaultAction).disabled(!canCommit).accessibilityLabel(L("完成"))
                }
            }
            .fileImporter(
                isPresented: $showFilePicker,
                allowedContentTypes: [UTType(filenameExtension: "srt") ?? .plainText, UTType(filenameExtension: "vtt") ?? .plainText, .plainText],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls): if let url = urls.first { selectedFile = .init(url: url) }
                case .failure(let error): errorMessage = error.localizedDescription
                }
            }
            .task(id: selectedFile?.id) {
                if let selectedFile { await session.readFile(selectedFile.url) }
            }
            .sheet(item: $selectingAssignment) { target in
                if let index = session.assignments.firstIndex(where: { $0.id == target.id }) {
                    TargetCuePickerSheet(assignment: session.assignments[index], allCues: session.item.cues, onSelect: {
                        session.assignments[index].cueID = $0
                        selectingAssignment = nil
                    }, onDismiss: { selectingAssignment = nil })
                }
            }
            .errorAlert(L("导入遇到问题"), message: combinedErrorBinding)
        }
        #if os(macOS)
        .frame(minWidth: 580, idealWidth: 640, minHeight: 460, idealHeight: 560)
        #endif
    }

    private var emptyFileSelectionView: some View {
        VStack(spacing: 16) {
            Spacer()
            ZStack {
                Circle().fill(Color.accentColor.opacity(0.1)).frame(width: 64, height: 64)
                Image(systemName: "doc.badge.plus").font(.system(size: 28)).foregroundStyle(Color.accentColor)
            }
            VStack(spacing: 6) {
                Text(L("选择字幕文件")).font(.headline)
                Text(L("SRT · VTT")).font(.subheadline).foregroundStyle(.secondary)
            }
            Button { showFilePicker = true } label: { Label(L("选择文件…"), systemImage: "folder") }
                .buttonStyle(.borderedProminent).keyboardShortcut("i").accessibilityLabel(L("选择本地字幕文件")).padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(24)
        .background(Color.voxlineControlBackground.opacity(0.3))
    }

    private var fileHeaderBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text.fill").foregroundStyle(Color.accentColor)
            if case .file(let fileName) = session.origin {
                Text(fileName).font(.subheadline.weight(.semibold)).lineLimit(1)
            } else if resumingUnmatched {
                Text(L("未分配译文")).font(.subheadline.weight(.semibold))
            }
            Spacer()
            if !resumingUnmatched {
                Button(L("更换文件…")) { showFilePicker = true }
                    .buttonStyle(.bordered).controlSize(.small).keyboardShortcut("i").accessibilityLabel(L("选择本地字幕文件"))
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10).background(Color.voxlineControlBackground)
    }

    private var originalEntriesPreview: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L("共解析 \(session.entries.count) 条原文字幕")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 14).padding(.vertical, 8).background(Color.voxlineControlBackground.opacity(0.5))
            Divider()
            List(Array(session.entries.enumerated()), id: \.element.id) { index, entry in
                HStack(alignment: .top, spacing: 12) {
                    Text("\(index + 1)").font(.caption2.monospacedDigit().bold()).foregroundStyle(.tertiary).frame(width: 32, alignment: .trailing)
                    VStack(alignment: .leading, spacing: 4) {
                        timeRangeText(entry.startMilliseconds, entry.endMilliseconds)
                        Text(entry.text).font(.body).textSelection(.enabled)
                    }
                }
                .padding(.vertical, 4)
            }
            .listStyle(.plain)
        }
    }

    private var translationAssignmentsPreview: some View {
        let matched = session.matchedCount
        let total = session.assignments.count
        let counts = session.cueAssignmentCounts
        return VStack(spacing: 0) {
            HStack {
                Text(L("已匹配 \(matched) / \(total) 条")).font(.caption.bold()).foregroundStyle(matched == total ? .green : .primary)
                Spacer()
                Text(L("待匹配译文")).font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14).padding(.vertical, 8).background(Color.voxlineControlBackground.opacity(0.5))
            Divider()
            List(Array(session.assignments.enumerated()), id: \.element.id) { index, assignment in
                let targetCue = assignment.cueID.flatMap { session.cuesByID[$0] }
                let isMerged = assignment.cueID.map { (counts[$0] ?? 0) > 1 } ?? false
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top) {
                        Text("\(index + 1)").font(.caption2.monospacedDigit().bold()).foregroundStyle(.tertiary).frame(width: 28, alignment: .leading)
                        VStack(alignment: .leading, spacing: 3) {
                            timeRangeText(assignment.entry.startMilliseconds, assignment.entry.endMilliseconds)
                            Text(assignment.entry.text).font(.system(size: 14, weight: .medium))
                        }
                        Spacer()
                        if isMerged {
                            Label(L("多对一合并"), systemImage: "arrow.triangle.merge")
                                .font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.orange.opacity(0.15), in: .capsule).foregroundStyle(.orange)
                        }
                    }
                    HStack(spacing: 8) {
                        Image(systemName: assignment.cueID != nil ? "link" : "link.badge.plus")
                            .font(.caption).foregroundStyle(assignment.cueID != nil ? Color.accentColor : Color.secondary)
                        if let targetCue {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(L("对应原文：")).font(.caption2).foregroundStyle(.secondary)
                                Text(targetCue.sourceText).font(.caption.bold()).lineLimit(2)
                            }
                        } else {
                            Text(L("待匹配")).font(.caption).foregroundStyle(.orange)
                        }
                        Spacer()
                        Menu {
                            Button(L("暂不匹配")) { session.assignments[index].cueID = nil }
                            if !assignment.candidateCueIDs.isEmpty {
                                Section(L("时间重叠推荐")) {
                                    ForEach(assignment.candidateCueIDs, id: \.self) { candidateID in
                                        if let cue = session.cuesByID[candidateID] {
                                            Button("\(TimecodeFormatter.formatTimestamp(milliseconds: cue.startMilliseconds)) · \(cue.sourceText)") {
                                                session.assignments[index].cueID = candidateID
                                            }
                                        }
                                    }
                                }
                            }
                            Button(L("在全部原文字幕中选择…")) { selectingAssignment = .init(id: assignment.id) }
                        } label: {
                            Text(assignment.cueID != nil ? L("更换目标") : L("选择目标")).font(.caption)
                        }
                        .buttonStyle(.bordered).controlSize(.small).menuIndicator(.hidden).accessibilityLabel(L("选择目标"))
                    }
                    .padding(8).background(Color.secondary.opacity(0.06), in: .rect(cornerRadius: 6))
                }
                .padding(.vertical, 4)
            }
            .listStyle(.plain)
        }
    }

    private func saveImportedSubtitles(replacingExisting: Bool) {
        do {
            if session.role == .original {
                try onCommitOriginal?(try session.originalSelection(), replacingExisting, session.item)
            } else {
                try onCommitTranslation?(session.assignments, replacingExisting, session.item)
            }
            dismiss()
        } catch { errorMessage = error.localizedDescription }
    }
}

private func timeRangeText(_ start: Int64, _ end: Int64) -> some View {
    Text("\(TimecodeFormatter.formatTimestamp(milliseconds: start)) → \(TimecodeFormatter.formatTimestamp(milliseconds: end))")
        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
}

private struct TargetCuePickerSheet: View {
    let assignment: SubtitleTranslationAssignment
    let allCues: [SubtitleCue]
    let onSelect: (UUID?) -> Void
    let onDismiss: () -> Void
    @State private var searchText = ""
    @State private var filteredCues: [SubtitleCue] = []

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("当前译文：")).font(.caption2).foregroundStyle(.secondary)
                    Text(assignment.entry.text).font(.subheadline.bold())
                    timeRangeText(assignment.entry.startMilliseconds, assignment.entry.endMilliseconds)
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(Color.voxlineControlBackground)
                Divider()
                List {
                    Button { onSelect(nil) } label: {
                        HStack {
                            Image(systemName: "xmark.circle").foregroundStyle(.secondary)
                            Text(L("保留为待匹配")).foregroundStyle(.primary)
                            Spacer()
                            if assignment.cueID == nil { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                        }
                    }
                    ForEach(filteredCues) { cue in
                        Button { onSelect(cue.id) } label: {
                            HStack(alignment: .top, spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    timeRangeText(cue.startMilliseconds, cue.endMilliseconds)
                                    Text(cue.sourceText).font(.body).foregroundStyle(.primary)
                                }
                                Spacer()
                                if assignment.cueID == cue.id { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .searchable(text: $searchText, prompt: Text(L("搜索原文字幕…")))
            }
            .task(id: searchText) {
                let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !query.isEmpty { do { try await Task.sleep(for: .milliseconds(150)) } catch { return } }
                guard !Task.isCancelled else { return }
                filteredCues = query.isEmpty ? allCues : allCues.filter { $0.sourceText.localizedCaseInsensitiveContains(query) }
            }
            .navigationTitle(L("选择匹配原文字幕"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L("关闭"), action: onDismiss) } }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 540, minHeight: 400, idealHeight: 480)
        #endif
    }
}
