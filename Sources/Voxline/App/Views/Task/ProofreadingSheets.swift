import AVFoundation
import SwiftUI
import VoxlineCore
import VoxlineMedia
import VoxlineWorkflow

enum ProofreadingSheet: Identifiable {
    case original, translation, unmatched, offset, brief
    case export, selectedExport, replace, range, history
    case insertion(startSeconds: Double), timing(SubtitleCue), splitting(SubtitleCue), merging([SubtitleCue])

    var id: Int {
        switch self {
        case .original: 0
        case .translation: 1
        case .unmatched: 2
        case .offset: 3
        case .history: 13
        case .range: 12
        case .replace: 11
        case .selectedExport: 5
        case .export: 4
        case .brief: 6
        case .insertion: 7
        case .timing: 8
        case .splitting: 9
        case .merging: 10
        }
    }
}

struct ProofreadingSheets: ViewModifier {
    @Bindable var session: ProofreadingSession
    let item: TaskMediaItem
    let taskID: UUID
    let library: TaskLibrary
    let queue: TaskProcessingQueue
    let playback: MediaPlaybackController
    let localAssociationRevision: Int
    @Environment(\.scenePhase) private var scenePhase
    @State private var loadedRequest: MediaPlaybackController.LoadRequest?

    func body(content: Content) -> some View {
        let request = MediaPlaybackController.LoadRequest(source: .init(item: item), localAssociationRevision: localAssociationRevision)
        content
            .errorAlert(L("任务操作失败"), message: $session.errorMessage)
            .task(id: request) {
                // Returning from AVKit full screen can restart the view task with the same player.
                guard loadedRequest != request || playback.player == nil else { return }
                loadedRequest = request
                await playback.loadMedia(for: item)
            }
            .onChange(of: TaskSyncCoordinator.shared.originalMediaState(for: item)) { _, state in
                guard playback.isMediaUnavailable, state == .synced || state == .available else { return }
                Task { await playback.loadMedia(for: item) }
            }
            .onChange(of: item.cues) { _, cues in session.updateMedia(item); playback.updateSubtitles(cues) }
            .onChange(of: item.checkpoint?.parameters.translation?.targetLanguage) { _, _ in session.updateMedia(item) }
            .onChange(of: item.effectiveBrief) { _, _ in session.updateMedia(item) }
            .onAppear { session.updateMedia(item) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    session.rememberPosition(mediaID: item.id, seconds: playback.isReady ? playback.currentTimeSeconds : nil)
                }
            }
            .onChange(of: playback.isReady) { _, ready in
                guard ready else { return }
                let seconds = UserDefaults.standard.double(forKey: "proofreading.\(item.id).seconds")
                if seconds > 0 && seconds < playback.durationSeconds { playback.seek(to: seconds) }
            }
            .task(id: session.searchQuery) { await session.refreshSearchResults() }
            .sheet(item: $session.sheet) { sheet in
                switch sheet {
                case .original:
                    SubtitleImportSheet(item: item) { selection, replacesExisting, snapshot in
                        let updated = try library.importOriginalSubtitles(selection, taskID: taskID,
                            comparedTo: snapshot, replacingExisting: replacesExisting)
                        session.recordSavedChange(updated, comparedTo: snapshot)
                    }
                case .translation:
                    SubtitleImportSheet(item: item, onCommit: saveTranslation)
                case .unmatched:
                    SubtitleImportSheet(resumingItem: item, onCommit: saveTranslation)
                case .offset:
                    TimeOffsetSheet(cues: item.cues, mediaDurationMilliseconds: item.media?.durationMilliseconds) { shifted, original in
                        try edit { try $0.replaceSubtitles(shifted, comparedTo: original) }
                    }
                case .history:
                    ModalSheetScaffold(title: L("修改历史"), icon: "clock.arrow.circlepath", width: 480) {
                        List(session.history.indices.reversed(), id: \.self) { index in
                            let revision = session.history[index]
                            Button {
                                do {
                                    try session.restore(index, in: item, onCommit: onCommit)
                                    session.sheet = nil
                                } catch { session.sheet = nil; session.errorMessage = error.localizedDescription }
                            } label: {
                                HStack {
                                    Text(L("版本 \(index) · \(revision.cues.count) 句"))
                                    Spacer()
                                    if index == session.cursor { Image(systemName: "checkmark") }
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(index == session.cursor)
                        }.frame(minHeight: 180, maxHeight: 400)
                    } footerLeading: {
                        Button(L("关闭")) { session.sheet = nil }
                    } footerTrailing: {
                        Text(L("选择版本恢复")).font(.caption)
                    }
                case .range:
                    if let settings = library.task(for: taskID)?.parameters.transcription {
                        RangeTranscriptionSheet(item: item, settings: settings, selected: session.selectedCues,
                                                position: playback.currentTimeSeconds) { updated, before in
                            try session.saveChanges(updated, comparedTo: before, onCommit: onCommit)
                            session.endSelection()
                        }
                    }
                case .replace:
                    SubtitleReplacementSheet(snapshot: item, selection: session.selectedCueIDs, query: session.searchQuery) { updated, before in
                        try session.saveChanges(updated, comparedTo: before, onCommit: onCommit)
                    }
                case .selectedExport:
                    BatchSubtitleSheet(items: [item], selection: session.selectedCueIDs)
                case .export:
                    MediaExportSheet(session: MediaExportSession(item: item, parameters: library.task(for: taskID)?.parameters),
                                     source: playback.player?.currentItem?.asset)
                case .brief:
                    TranslationBriefSheet(initialBrief: item.effectiveBrief) { brief in
                        try edit { $0.translationBrief = brief ?? TranslationBrief() }
                    }
                case .insertion(let time):
                    InsertSubtitleSheet(initialStartSeconds: time) { cue in try edit { try $0.insertSubtitle(cue) } }
                case .timing(let cue):
                    AdjustTimingSheet(cue: cue) { start, end in
                        try edit { try $0.setSubtitleTiming(comparedTo: cue, startMilliseconds: start, endMilliseconds: end) }
                    }
                case .splitting(let cue):
                    SplitSubtitleSheet(cue: cue) { time, s1, s2, t1, t2 in
                        try edit { try $0.splitSubtitle(comparedTo: cue, atMilliseconds: time, firstSourceText: s1,
                            secondSourceText: s2, firstTranslationText: t1, secondTranslationText: t2) }
                    }
                case .merging(let cues):
                    MergeSubtitlesSheet(cues: cues) { source, translation in
                        try edit { try $0.mergeSubtitles(comparedTo: cues, sourceText: source, translationText: translation) }
                    }
                }
            }
            .confirmationDialog(String(localized: "清除已有字幕并改用语音识别？", bundle: appLocalizationBundle),
                isPresented: $session.confirmingSpeechRecognition, titleVisibility: .visible) {
                Button(String(localized: "改用语音识别", bundle: appLocalizationBundle), role: .destructive) {
                    do {
                        let updated = try library.useSpeechRecognition(taskID: taskID, comparedTo: item)
                        session.recordSavedChange(updated, comparedTo: item)
                    } catch { session.errorMessage = error.localizedDescription }
                }
                Button(String(localized: "取消", bundle: appLocalizationBundle), role: .cancel) {}
            } message: {
                Text(String(localized: "将清除当前媒体的原文和译文。", bundle: appLocalizationBundle))
            }
            .alert(L("重新转写当前媒体？"),
                isPresented: Binding(get: { session.retranscribingItem != nil }, set: { if !$0 { session.retranscribingItem = nil } }),
                presenting: session.retranscribingItem) { original in
                Button(L("重新转写"), role: .destructive) {
                    do { try queue.retranscribe(taskID: taskID, comparedTo: original) }
                    catch { session.errorMessage = error.localizedDescription }
                }
                Button(L("取消"), role: .cancel) {}
            } message: { _ in
                Text(L("将立即清除当前媒体的原文、译文、校对修改和简报，按任务设置重新转写。若已启用翻译，转写后会自动翻译。此操作无法撤销。"))
            }
            .confirmationDialog(session.isSelecting ? L("重新翻译所选字幕？") : L("重新翻译全部字幕？"),
                isPresented: Binding(get: { session.retranslatingCues != nil }, set: { if !$0 { session.retranslatingCues = nil } }),
                titleVisibility: .visible, presenting: session.retranslatingCues) { selected in
                Button(L("重译")) { session.retranslate(selected, taskID: taskID, mediaID: item.id, queue: queue) }
                Button(L("取消"), role: .cancel) {}
            }
            .confirmationDialog(L("润色所选字幕？"),
                isPresented: Binding(get: { session.polishingCues != nil }, set: { if !$0 { session.polishingCues = nil } }),
                titleVisibility: .visible, presenting: session.polishingCues) { selected in
                Button(L("润色")) { session.retranslate(selected, taskID: taskID, mediaID: item.id, queue: queue, mode: .polish) }
                Button(L("取消"), role: .cancel) {}
            } message: { selected in
                Text(L("将结合上下文、时长与术语表对 \(selected.count) 句译文进行审校润色。"))
            }
    }

    private func edit(_ change: (inout TaskMediaItem) throws -> Void) throws {
        var updated = item
        try change(&updated)
        try session.saveChanges(updated, comparedTo: item, onCommit: onCommit)
        session.endSelection()
    }

    private func onCommit(_ updated: TaskMediaItem, _ original: TaskMediaItem) throws {
        try library.updateItem(updated, taskID: taskID, comparedTo: original)
    }

    private func saveTranslation(_ assignments: [SubtitleTranslationAssignment], replacingExisting: Bool,
                                 comparedTo snapshot: TaskMediaItem) throws {
        var updated = snapshot
        try updated.importTranslations(assignments, comparedTo: snapshot.cues, replacingExisting: replacingExisting)
        try session.saveChanges(updated, comparedTo: snapshot, onCommit: onCommit)
    }
}

struct ProofreadingFilter: View {
    @Bindable var session: ProofreadingSession

    var currentLabel: String {
        switch session.filter {
        case .all: L("全部")
        case .pending: L("未翻译 \(session.pendingCount)")
        case .failed: L("翻译失败 \(session.failedCount)")
        case .issue(.translation): L("翻译问题")
        case .issue(.timing): L("时间问题")
        case .issue(.speed): L("阅读速度")
        case .issue(.repetition): L("重复内容")
        case .flagged: L("待检查 \(session.flaggedCount)")
        }
    }

    var body: some View {
        Picker(L("筛选字幕"), selection: $session.filter) {
            Text(L("全部")).tag(ProofreadingSession.Filter.all)
            Text(L("翻译问题")).tag(ProofreadingSession.Filter.issue(.translation))
            Text(L("时间问题")).tag(ProofreadingSession.Filter.issue(.timing))
            Text(L("阅读速度")).tag(ProofreadingSession.Filter.issue(.speed))
            Text(L("重复内容")).tag(ProofreadingSession.Filter.issue(.repetition))
            Text(L("未翻译 \(session.pendingCount)")).tag(ProofreadingSession.Filter.pending)
            Text(L("翻译失败 \(session.failedCount)")).tag(ProofreadingSession.Filter.failed)
            Text(L("待检查 \(session.flaggedCount)")).tag(ProofreadingSession.Filter.flagged)
        }
        .disabled(session.editingSnapshot != nil)
    }
}

struct SelectedCueActions: View {
    let session: ProofreadingSession
    let item: TaskMediaItem
    let busy: Bool

    var body: some View {
        Menu {
            Button(L("局部重新转写")) { session.sheet = .range }
                .disabled(!session.selectionIsContinuous || busy || item.media == nil)
            Button(L("导出所选字幕")) { session.sheet = .selectedExport }
            Button(L("查找与替换")) { session.sheet = .replace }.disabled(busy)
        } label: { Label(L("所选字幕"), systemImage: "ellipsis.circle") }
        .labelStyle(.iconOnly).disabled(session.selectedCueIDs.isEmpty)
    }
}

struct SelectedTranslationActions: View {
    let session: ProofreadingSession
    let item: TaskMediaItem

    var body: some View {
        let selected = session.selectedCues
        Menu {
            Button(L("重译"), systemImage: "arrow.triangle.2.circlepath") { session.retranslatingCues = selected }
            if item.supportsRevision {
                Button(L("润色"), systemImage: "sparkles") { session.polishingCues = selected }
                    .disabled(!selected.allSatisfy(\.hasTranslation))
            }
        } label: {
            Label(L("翻译所选字幕"), systemImage: "character.bubble")
        }
        .disabled(selected.isEmpty)
    }
}

struct CloudOriginalDownload: View {
    let item: TaskMediaItem
    @Binding var error: String?
    private let sync = TaskSyncCoordinator.shared

    var body: some View {
        if let identity = item.media, let state = sync.originalMediaState(for: item) {
            let size = ByteCountFormatter.string(fromByteCount: identity.byteCount, countStyle: .file)
            switch state {
            case .downloading:
                TransferProgress(fraction: sync.downloadFraction(for: identity)) {
                    Text(L("正在下载 \(size)"))
                }.frame(maxWidth: 180)
            case .notDownloaded, .failed:
                HStack(spacing: 4) {
                    Text(size).font(.caption.monospacedDigit())
                    DownloadButton(title: item.title, cloud: true, retry: state.isFailure) {
                        do { try sync.requestDownload(sync.originalMediaURL(for: identity)) }
                        catch { self.error = error.localizedDescription }
                    }
                }
            default: EmptyView()
            }
        }
    }
}

struct PlaybackQualityMenu: View {
    let playback: MediaPlaybackController
    let session: ProofreadingSession

    var body: some View {
        Menu(L("播放画质"), systemImage: "wand.and.stars") {
            Picker(L("播放画质"), selection: Binding(get: { playback.playbackEnhancement }, set: { engine in
                Task {
                    do { try await playback.setPlaybackEnhancement(engine) }
                    catch { session.errorMessage = error.localizedDescription }
                }
            })) {
                Text(L("关闭增强")).tag(nil as VideoEnhancement.Engine?)
                Text(verbatim: "Core Image").tag(Optional(VideoEnhancement.Engine.coreImage))
                Text(L("Apple 超分")).tag(Optional(VideoEnhancement.Engine.apple))
                    .disabled(!VideoEnhancement.supportsRealtime)
            }.pickerStyle(.inline)
        }.disabled(!playback.isReady || playback.changingEnhancement)
    }
}

private struct SubtitleReplacementSheet: View {
    @State var snapshot: TaskMediaItem
    @State var selection: Set<UUID>
    @State var query: String
    let save: (TaskMediaItem, TaskMediaItem) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var kind = SRTOutputKind.bilingual
    @State private var replacement = ""
    @State private var sensitive = false
    @State private var matches: [SubtitleReplacement] = []
    @State private var error: String?

    var body: some View {
        ModalSheetScaffold(title: L("查找与替换"), icon: "magnifyingglass", width: 560) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    TextField(L("查找"), text: $query)
                    TextField(L("替换为"), text: $replacement)
                }.textFieldStyle(.roundedBorder)
                SubtitleKindPicker(title: L("字幕类型"), selection: $kind).pickerStyle(.segmented)
                Toggle(L("区分大小写"), isOn: $sensitive)
                if !selection.isEmpty { Text(L("已选 \(selection.count) 句")) }
                if let error { Text(error).foregroundStyle(.red) }
                Text(L("\(matches.reduce(0) { $0 + $1.count }) 处 · \(matches.count) 句"))
                List(matches, id: \.original.id) { match in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(match.original.sourceText).foregroundStyle(.secondary)
                            Text(match.updated.sourceText)
                            if case .succeeded(let old, _) = match.original.translation, match.original.translation != match.updated.translation {
                                Text(old).foregroundStyle(.secondary)
                                if case .succeeded(let text, _) = match.updated.translation { Text(text) }
                            }
                        }
                        Spacer()
                        Button(L("替换")) { apply([match]) }.buttonStyle(.bordered)
                    }
                }.frame(minHeight: 180, maxHeight: 360)
            }.padding()
        } footerLeading: {
            Button(L("关闭")) { dismiss() }
        } footerTrailing: {
            Button(L("全部替换")) { apply(matches) }.disabled(matches.isEmpty)
        }
        .onChange(of: kind) { preview() }
        .onChange(of: sensitive) { preview() }
        .onChange(of: query) { preview() }
        .onChange(of: replacement) { preview() }
        .onAppear { preview() }
    }

    private func preview() {
        error = nil
        do {
            let cues = selection.isEmpty ? snapshot.cues : snapshot.cues.filter { selection.contains($0.id) }
            matches = try SubtitleReplacement.matches(in: cues, query: query, replacement: replacement,
                                                       kind: kind, caseSensitive: sensitive)
        } catch { matches = []; self.error = error.localizedDescription }
    }

    private func apply(_ changes: [SubtitleReplacement]) {
        do {
            let updates = Dictionary(uniqueKeysWithValues: changes.map { ($0.original.id, $0.updated) })
            var item = snapshot
            try item.replaceSubtitles(item.cues.map { updates[$0.id] ?? $0 }, comparedTo: snapshot.cues)
            try save(item, snapshot)
            snapshot = item
            matches.removeAll { updates[$0.original.id] != nil }
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

private struct RangeTranscriptionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: TaskMediaItem
    let settings: TranscriptionSettings
    let save: (TaskMediaItem, TaskMediaItem) throws -> Void
    @State private var start: String
    @State private var end: String
    @State private var preview: [SubtitleCue] = []
    @State private var operation: Task<Void, Never>?
    @State private var error: String?

    init(item: TaskMediaItem, settings: TranscriptionSettings, selected: [SubtitleCue], position: Double,
         save: @escaping (TaskMediaItem, TaskMediaItem) throws -> Void) {
        _snapshot = State(initialValue: item)
        self.settings = settings
        self.save = save
        let from = selected.first?.startMilliseconds ?? Int64(position * 1000)
        let to = selected.map(\.endMilliseconds).max() ?? min(from + 30000, item.media?.durationMilliseconds ?? from)
        _start = State(initialValue: String(Double(from) / 1000))
        _end = State(initialValue: String(Double(to) / 1000))
    }

    private var range: Range<Int64>? {
        guard let a = Double(start), let b = Double(end),
              let from = Int64(exactly: (a * 1000).rounded()), let to = Int64(exactly: (b * 1000).rounded()),
              from >= 0, from < to, let media = snapshot.media, to <= media.durationMilliseconds else { return nil }
        return from..<to
    }

    var body: some View {
        let current = range
        let old = snapshot.cues.filter { cue in
            guard let current else { return false }
            return cue.startMilliseconds < current.upperBound && cue.endMilliseconds > current.lowerBound
        }
        let cutsCue = old.contains { $0.startMilliseconds < (current?.lowerBound ?? 0) || $0.endMilliseconds > (current?.upperBound ?? 0) }
        ModalSheetScaffold(title: L("局部重新转写"), icon: "waveform", width: 580) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(L("开始（秒）"))
                    TextField("0", text: $start)
                    Text(L("结束（秒）"))
                    TextField("30", text: $end)
                }.textFieldStyle(.roundedBorder).disabled(operation != nil)
                if current == nil { Text(L("请输入媒体内的有效时间范围。")).foregroundStyle(.orange) }
                if cutsCue {
                    Button(L("扩展到完整字幕边界")) {
                        guard let current else { return }
                        start = String(Double(min(current.lowerBound, old.map(\.startMilliseconds).min() ?? current.lowerBound)) / 1000)
                        end = String(Double(max(current.upperBound, old.map(\.endMilliseconds).max() ?? current.upperBound)) / 1000)
                    }
                }
                Text(L("沿用任务的转写设置。确认替换后，范围内的旧字幕及译文会被新原文取代。")).font(.caption)
                if settings.cloud != nil { Text(L("所选音频将发送至任务配置的云端转写服务。")).foregroundStyle(.orange) }
                if let error { Text(error).foregroundStyle(.red) }
                if operation != nil { ProgressView() }
                List {
                    Section(L("原字幕")) { ForEach(old) { line($0) } }
                    if !preview.isEmpty {
                        Section(L("新字幕")) { ForEach(preview) { line($0) } }
                    }
                }.frame(minHeight: 220, maxHeight: 420)
            }.padding()
        } footerLeading: {
            Button(L("取消")) { operation?.cancel(); dismiss() }
        } footerTrailing: {
            if preview.isEmpty {
                Button(L("预览转写")) {
                    guard let current else { return }
                    error = nil
                    operation = Task {
                        defer { operation = nil }
                        do {
                            preview = try await ConfiguredMediaTranscriptionPipeline().preview(
                                item: snapshot, range: current, settings: settings)
                        } catch is CancellationError { return }
                        catch { self.error = error.localizedDescription }
                    }
                }.disabled(operation != nil || current == nil || cutsCue)
            } else {
                Button(L("确认替换")) {
                    do {
                        var item = snapshot
                        let ids = Set(old.map(\.id))
                        try item.replaceSubtitles(snapshot.cues.filter { !ids.contains($0.id) } + preview, comparedTo: snapshot.cues)
                        try save(item, snapshot)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.disabled(current == nil || cutsCue)
            }
        }
        .onChange(of: current) { preview = []; error = nil }
        .onDisappear { operation?.cancel() }
    }

    private func line(_ cue: SubtitleCue) -> some View {
        VStack(alignment: .leading) {
            Text(TimecodeFormatter.formatTimestamp(milliseconds: cue.startMilliseconds)).font(.caption.monospacedDigit())
            Text(cue.sourceText)
            if case .succeeded(let text, _) = cue.translation { Text(text).foregroundStyle(.secondary) }
        }
    }
}
