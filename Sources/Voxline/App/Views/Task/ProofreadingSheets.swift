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
                    RangeTranscriptionSheet(item: item, selected: session.selectedCues, position: playback.currentTimeSeconds,
                                            queue: queue, taskID: taskID) { updated, before in
                        try session.saveChanges(updated, comparedTo: before, onCommit: onCommit)
                        session.endSelection()
                    }
                case .replace:
                    SubtitleReplacementSheet(snapshot: item, selection: session.selectedCueIDs, input: .init(query: session.searchQuery)) { updated, before in
                        try session.saveChanges(updated, comparedTo: before, onCommit: onCommit)
                    }
                case .selectedExport:
                    MediaExportSheet(session: MediaExportSession(item: session.selectedItem(from: item)), selectionOnly: true)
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
                .disabled(!session.selectionIsContinuous || busy || !item.hasSourceSubtitles)
            Button(L("导出所选字幕")) { session.sheet = .selectedExport }
            Button(L("查找与替换")) { session.sheet = .replace }.disabled(busy)
            if item.canRetranslate {
                Button(L("重译"), systemImage: "arrow.triangle.2.circlepath") { session.retranslatingCues = session.selectedCues }
                    .disabled(busy)
                if item.supportsRevision {
                    Button(L("润色"), systemImage: "sparkles") { session.polishingCues = session.selectedCues }
                        .disabled(busy || !session.selectedCues.allSatisfy(\.hasTranslation))
                }
            }
        } label: { Label(L("所选字幕"), systemImage: "ellipsis.circle") }
        .labelStyle(.iconOnly).disabled(session.selectedCueIDs.isEmpty)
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
