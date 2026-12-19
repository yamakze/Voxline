#if os(macOS)
import AVKit
import Observation
import SwiftUI
import VoxlineCore
import VoxlineMedia
import VoxlineWorkflow

public struct MediaDetailProofreadingView: View {
    let taskID: UUID
    let initialOutputKind: SRTOutputKind
    let item: TaskMediaItem
    let onCommit: (TaskMediaItem, TaskMediaItem) throws -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable private var session: ProofreadingSession
    @State private var playbackController = MediaPlaybackController()
    @FocusState private var workspaceFocused: Bool
    @State private var visibleIDs: [UUID] = []
    @State private var offlineCueID: UUID?
    @State private var scrollTarget: UUID?
    @State private var followsPlayback = true
    @State private var queue = TaskProcessingQueue.shared
    @FocusState private var isSearchFocused: Bool

    @State private var showTimeOffsetSheet = false
    @State private var showSRTExportSheet = false
    @State private var showEmbeddingSheet = false
    @State private var showBurnInSheet = false
    @State private var showRelinkSheet = false
    @State private var localAssociationRevision = 0
    @State private var importState = SubtitleImportState()
    @State private var structureState = SubtitleStructureState()

    let onBack: () -> Void

    init(taskID: UUID, initialOutputKind: SRTOutputKind, item: TaskMediaItem, session: ProofreadingSession,
         onCommit: @escaping (TaskMediaItem, TaskMediaItem) throws -> Void, onBack: @escaping () -> Void) {
        self.taskID = taskID; self.initialOutputKind = initialOutputKind; self.item = item
        self.onCommit = onCommit; self.onBack = onBack; self.session = session
    }

    public var body: some View {
        VStack(spacing: 0) {
            Divider()
            GeometryReader { geometry in
                HSplitView {
                    quickTimePlayerPane.frame(minWidth: 360, idealWidth: geometry.size.width * (session.readingMode ? 0.55 : 0.44))
                    podcastsTranscriptPane.frame(minWidth: 444, maxWidth: .infinity, maxHeight: .infinity)
                }
                .id(session.readingMode)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusable().focusEffectDisabled().focused($workspaceFocused)
        .focusedValue(\.cueCommands, isSearchFocused || session.editingSnapshot != nil ? nil : cueCommands)
        .focusedSceneValue(\.advanceEdit, session.editingSnapshot == nil ? nil : { saveEdit(advance: true) })
        .focusedSceneValue(\.findSubtitle, session.editingSnapshot == nil ? { isSearchFocused = true } : nil)
        .onChange(of: session.filter) { workspaceFocused = true }
        .onChange(of: session.editingSnapshot?.id) { _, id in
            if let id { scrollTarget = id } else { workspaceFocused = true }
        }
        .toolbar { toolbarItems }
        .errorAlert(L("无法更新“\(item.title)”的字幕"), message: $session.errorMessage)
        .task(id: MediaPlaybackController.LoadRequest(source: .init(item: item), localAssociationRevision: localAssociationRevision)) {
            await playbackController.loadMedia(for: item)
        }
        .onChange(of: item.cues) { _, cues in session.updateSubtitles(cues); playbackController.updateSubtitles(cues) }
        .onChange(of: playbackController.errorMessage) { _, message in if playbackController.isReady, let message { session.errorMessage = message } }
        .onAppear { session.updateSubtitles(item.cues); workspaceFocused = true }
        .task(id: session.searchQuery) { await session.refreshSearchResults() }
        .onDisappear { playbackController.releaseMedia() }
        .sheet(isPresented: $showTimeOffsetSheet) {
            TimeOffsetSheet(cues: item.cues, mediaDurationMilliseconds: item.media?.durationMilliseconds) { shifted, originalCues in
                guard item.cues == originalCues else { throw CheckpointError.editedCue }
                var updated = item
                try updated.replaceSubtitles(shifted, comparedTo: originalCues)
                try session.saveChanges(updated, comparedTo: item, onCommit: onCommit)
            }
        }
        .sheet(isPresented: $showSRTExportSheet) {
            SRTExportSheet(mediaTitle: item.media?.fileName ?? item.title, cues: item.cues, media: item.media, initialKind: initialOutputKind)
        }
        .sheet(isPresented: $showEmbeddingSheet) { SubtitleEmbeddingSheet(item: item, task: TaskLibrary.shared.task(for: taskID)) }
        .sheet(isPresented: $showBurnInSheet) { SubtitleBurnInSheet(item: item) }
        .sheet(isPresented: $showRelinkSheet) {
            MediaRelinkSheet(item: item) { updated, original in
                if updated != original { try onCommit(updated, original) }
                TaskLibrary.shared.notifyMediaAssociated(taskID: taskID)
                if MediaPlaybackController.SourceIdentity(item: updated) == MediaPlaybackController.SourceIdentity(item: original) {
                    localAssociationRevision += 1
                }
            }
        }
        .subtitleImportSheets(state: importState, item: item, taskID: taskID, library: TaskLibrary.shared, session: session, onCommit: onCommit)
        .subtitleStructureSheets(state: structureState, item: item, session: session, onCommit: onCommit)
        .confirmationDialog(L("重新翻译全部字幕？"), isPresented: Binding(get: { session.retranslatingCues != nil }, set: { if !$0 { session.retranslatingCues = nil } }), titleVisibility: .visible) {
            if let selected = session.retranslatingCues {
                Button(L("重译")) {
                    do { try queue.startRetranslation(taskID: taskID, mediaID: item.id, cueIDs: selected.map(\.id)) }
                    catch { session.errorMessage = error.localizedDescription }
                }
            }
            Button(L("取消"), role: .cancel) {}
        }
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button(action: onBack) { Image(systemName: "chevron.left") }.keyboardShortcut("[").help(L("返回任务队列 (⌘[)"))
        }
        ToolbarItem(placement: .principal) { Text(item.title).font(.headline).lineLimit(1) }
        ToolbarItemGroup(placement: .primaryAction) {
            if queue.taskID == taskID, queue.mediaID == item.id {
                Button(queue.isCancelling ? L("正在取消…") : L("取消处理")) {
                    do { try queue.cancel(mediaID: item.id) } catch { session.errorMessage = error.localizedDescription }
                }
                .keyboardShortcut(".", modifiers: [.command, .shift]).disabled(queue.isCancelling)
            }
            TranscriptionRecoveryMenu(taskID: taskID, item: item, queue: queue, playback: playbackController, session: session)
            Button(L("添加字幕…"), systemImage: "plus") { structureState.insert(at: playbackController.currentTimeSeconds) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(queue.taskID == taskID || session.editingSnapshot?.id != nil).help(L("添加字幕"))
            if session.editingSnapshot == nil && !isSearchFocused {
                Button(L("撤销"), systemImage: "arrow.uturn.backward") {
                    do { try session.undo(in: item, onCommit: onCommit) } catch { session.errorMessage = error.localizedDescription }
                }
                .disabled(!session.canUndo(in: item) || queue.taskID == taskID)
                .keyboardShortcut("z", modifiers: [.command]).help(L("撤销最近一次编辑 (⌘Z)"))
            } else {
                Button(L("撤销"), systemImage: "arrow.uturn.backward") {}.disabled(true)
            }
            Menu {
                SubtitleImportActions(state: importState, item: item, isDisabled: queue.taskID == taskID || session.editingSnapshot != nil)
                Divider()
                Button(L("整体时间偏移…"), systemImage: "clock") { showTimeOffsetSheet = true }
                    .disabled(item.cues.isEmpty || session.editingSnapshot?.id != nil)
                Button(L("重译全部字幕…"), systemImage: "character.bubble") { session.retranslatingCues = item.cues }
                    .disabled(item.cues.isEmpty || session.editingSnapshot?.id != nil || queue.taskID != nil || !item.canRetranslate)
                Divider()
                Button(L("重新关联媒体…"), systemImage: "link.badge.plus") { showRelinkSheet = true }.disabled(queue.taskID == taskID)
            } label: { Label(L("工具"), systemImage: "ellipsis.circle") }
                .menuIndicator(.hidden).help(L("校对与媒体工具"))

            Menu {
                Section(L("字幕文件")) { Button(L("导出字幕文件…"), systemImage: "doc.text") { showSRTExportSheet = true }.keyboardShortcut("e", modifiers: [.command, .shift]) }
                if item.kind == .video {
                    Section(L("视频内嵌")) {
                        Button(L("内封软字幕…"), systemImage: "captions.bubble") { showEmbeddingSheet = true }.keyboardShortcut("e", modifiers: [.command, .option])
                        Button(L("烧录硬字幕…"), systemImage: "film.stack") { showBurnInSheet = true }.keyboardShortcut("b", modifiers: [.command, .shift])
                    }
                }
            } label: { Label(L("导出"), systemImage: "square.and.arrow.up") }
                .menuIndicator(.hidden)
                .disabled(item.cues.isEmpty || session.editingSnapshot?.id != nil)
                .help(L("导出字幕或包含字幕的媒体文件"))
        }
    }

    private var quickTimePlayerPane: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                if let player = playbackController.player, playbackController.isReady {
                    if item.kind == .video {
                        NativeVideoPlayer(player: player, pausedFrame: playbackController.pausedVideoFrame?.image)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.black, ignoresSafeAreaEdges: [])
                    } else {
                        ZStack {
                            Color(nsColor: .windowBackgroundColor)
                            VStack(spacing: 14) {
                                ZStack {
                                    Circle().fill(LinearGradient(colors: [.purple.opacity(0.8), .blue.opacity(0.8)], startPoint: .topLeading, endPoint: .bottomTrailing))
                                        .frame(width: 140, height: 140).shadow(color: .purple.opacity(0.3), radius: 20, y: 10)
                                    Image(systemName: "waveform").font(.system(size: 60, weight: .light)).foregroundStyle(.white)
                                }
                                Text(item.title).font(.title3.bold())
                                Text(L("本地原生音频 · 逐句同步")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    mediaUnavailablePlaceholder
                }

                if playbackController.isReady, !playbackController.activeSubtitles.isEmpty {
                    activeSubtitleOverlay
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            ProofreadingPlayerControls(playback: playbackController, style: .docked, audioTrackID: item.media?.audioTrackID)
        }
    }

    private var mediaUnavailablePlaceholder: some View {
        ZStack {
            Color.black.opacity(0.9)
            VStack(spacing: 12) {
                if playbackController.isLoading {
                    ProgressView(L("正在加载媒体…")).foregroundStyle(.white)
                } else {
                    Image(systemName: item.kind == .video ? "video.badge.plus" : "waveform.badge.plus")
                        .font(.system(size: 48)).foregroundStyle(.white.opacity(0.6))
                    Text(item.media == nil ? L("媒体待关联") : L("无法播放媒体")).font(.headline).foregroundStyle(.white)
                    Text(playbackController.errorMessage ?? L("本地媒体文件已移动或无法访问。"))
                        .font(.caption).foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center).padding(.horizontal, 24)
                    HStack {
                        Button(L("重新关联"), systemImage: "link") { showRelinkSheet = true }
                        if item.media != nil {
                            if TaskSyncCoordinator.shared.originalMediaState(for: item) == .notDownloaded,
                               let identity = item.media,
                               let cloudURL = try? TaskSyncCoordinator.shared.originalMediaURL(for: identity) {
                                Button(L("下载"), systemImage: "icloud.and.arrow.down") {
                                    do { try TaskSyncCoordinator.shared.requestDownload(cloudURL) }
                                    catch { session.errorMessage = error.localizedDescription }
                                }
                            }
                            Button(L("重试播放"), systemImage: "arrow.clockwise") { Task { await playbackController.loadMedia(for: item) } }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var activeSubtitleOverlay: some View {
        VStack(spacing: 8) {
            ForEach(playbackController.activeSubtitles) { cue in
                VStack(spacing: 3) {
                    if session.previewKind != .translation {
                        Text(cue.sourceText)
                            .font(.system(size: session.previewKind == .bilingual ? 13 : 17, weight: session.previewKind == .bilingual ? .medium : .semibold, design: .rounded))
                            .foregroundStyle(session.previewKind == .bilingual ? .white.opacity(0.85) : .white)
                    }
                    if session.previewKind != .source {
                        if case .succeeded(let trans, _) = cue.translation {
                            Text(trans)
                                .font(.system(size: session.previewKind == .bilingual ? 16 : 17, weight: session.previewKind == .bilingual ? .bold : .semibold, design: .rounded))
                                .foregroundStyle(session.previewKind == .bilingual ? Color(red: 1.0, green: 0.82, blue: 0.35) : .white)
                        } else {
                            let isFailed: Bool = if case .failed = cue.translation { true } else { false }
                            Text(isFailed ? L("翻译失败") : L("未翻译")).font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
            }
        }
        .multilineTextAlignment(.center).padding(.horizontal, 18).padding(.vertical, 10)
        .subtitleOverlaySurface().padding(.bottom, 20).padding(.horizontal, 24)
        .transition(reduceMotion ? .identity : .opacity)
    }

    private var cueCommands: CueCommands {
        let player = playbackController
        let active = player.activeSubtitle
        let currentID = player.isReady ? active?.id : offlineCueID
        let current = player.isReady && session.filter == .all && session.searchQuery.isEmpty
            ? active : currentID.flatMap { id in session.transcriptRows.first { $0.id == id }?.cue }
        return CueCommands(
            play: player.isReady ? { player.togglePlayPause() } : nil,
            move: { forward in
                let ms = Int64(player.currentTimeSeconds * 1000)
                if let cue = session.adjacentCue(to: currentID, at: ms, forward: forward) {
                    scrollTarget = cue.id
                    selectCue(cue)
                }
            },
            edit: current.map { cue in { session.beginEditing(cue) } },
            replay: active.map { cue in { player.seek(to: Double(cue.startMilliseconds) / 1000, resumePlayback: true) } },
            loop: active.map { cue in { player.setLoop(player.loopedCue == nil ? cue : nil) } }
        )
    }

    private func selectCue(_ cue: SubtitleCue) {
        followsPlayback = true
        if playbackController.isReady { playbackController.seek(toMilliseconds: cue.startMilliseconds) }
        else { offlineCueID = cue.id }
    }

    private func saveEdit(advance: Bool = false) {
        do {
            try session.saveEditing(in: item, advance: advance, onCommit: onCommit)
            if let next = session.editingSnapshot { selectCue(next) }
        } catch { session.errorMessage = error.localizedDescription }
    }

    private var transcriptSummary: some View {
        HStack(spacing: 10) {
            if queue.taskID == taskID, queue.mediaID == item.id {
                Text(queue.progressText ?? L("处理中")).lineLimit(1)
            } else { MediaStatusBadge(status: item.status) }
            Text(L("\(item.cues.count) 句字幕"))
            Text(L("已翻译 \(item.cues.count - session.pendingCount - session.failedCount)"))
            Spacer(minLength: 0)
            Picker(L("筛选字幕"), selection: $session.filter) {
                Text(L("全部")).tag(ProofreadingSession.Filter.all)
                Text(L("未翻译 \(session.pendingCount)")).tag(ProofreadingSession.Filter.pending)
                Text(L("翻译失败 \(session.failedCount)")).tag(ProofreadingSession.Filter.failed)
            }
            .labelsHidden().fixedSize().disabled(session.editingSnapshot != nil)
        }
        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        .padding(.horizontal, 16).padding(.vertical, 6)
    }

    private var podcastsTranscriptPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker(L("模式"), selection: $session.previewKind) {
                    Text(L("原文")).tag(SRTOutputKind.source)
                    Text(L("译文")).tag(SRTOutputKind.translation)
                    Text(L("双语")).tag(SRTOutputKind.bilingual)
                }
                .pickerStyle(.segmented).frame(width: 170)
                Button { session.readingMode.toggle(); workspaceFocused = true } label: {
                    Image(systemName: session.readingMode ? "text.alignleft" : "textformat.size.larger")
                }
                .buttonStyle(.plain).help(session.readingMode ? L("双语校对布局") : L("沉浸跟读布局"))
                .disabled(session.editingSnapshot != nil)
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                    TextField(L("在字幕中搜索…"), text: $session.searchQuery).focused($isSearchFocused).textFieldStyle(.plain).font(.caption)
                        .onExitCommand { session.searchQuery = ""; workspaceFocused = true }
                        .onSubmit { workspaceFocused = true }
                    if !session.searchQuery.isEmpty {
                        Button { session.searchQuery = "" } label: { Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.secondary) }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 9).padding(.vertical, 4.5)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(isSearchFocused ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: 1))
                .frame(maxWidth: 200).disabled(session.editingSnapshot != nil)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.regularMaterial, ignoresSafeAreaEdges: [])
            .overlay(alignment: .bottom) { Rectangle().fill(Color(nsColor: .separatorColor).opacity(0.4)).frame(height: 1) }

            transcriptSummary
            if item.cues.isEmpty {
                ContentUnavailableView {
                    Label(L("暂无逐句字幕"), systemImage: "quote.bubble")
                } description: {
                    Text(L("原文字幕未就绪"))
                } actions: {
                    Button(L("导入原文字幕…")) { importState.presentation = .original }
                        .buttonStyle(.borderedProminent).disabled(queue.taskID == taskID || item.media == nil)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    let activeIDs = Set(playbackController.activeSubtitles.map(\.id))
                    let canRetranslate = queue.taskID == nil && item.canRetranslate
                    ScrollView {
                        LazyVStack(spacing: session.readingMode ? 8 : 4) {
                            ForEach(session.transcriptRows) { row in
                                ProofreadingCueRow(
                                    cue: row.cue, nextCue: row.nextCue, session: session,
                                    isActive: playbackController.isReady ? activeIDs.contains(row.cue.id) : offlineCueID == row.cue.id,
                                    isPast: row.cue.endMilliseconds <= playbackController.completedSubtitleEndMilliseconds,
                                    canRetranslate: canRetranslate, isTaskRunning: queue.taskID == taskID,
                                    onSeek: { _ in workspaceFocused = true; selectCue(row.cue) },
                                    onRetranslate: { cue in
                                        do { try queue.startRetranslation(taskID: taskID, mediaID: item.id, cueIDs: [cue.id]) }
                                        catch { session.errorMessage = error.localizedDescription }
                                    },
                                    onSaveEdit: { saveEdit() },
                                    onAdjustTiming: { structureState.presentation = .timing($0) },
                                    onSplit: { structureState.presentation = .splitting($0) },
                                    onMerge: { structureState.presentation = .merging($0) },
                                    onDelete: deleteCue
                                )
                                .id(row.cue.id)
                            }
                        }
                        .scrollTargetLayout()
                        .padding(.vertical, 18).padding(.horizontal, 10)
                    }
                    .onScrollPhaseChange { _, phase in if phase == .tracking || phase == .interacting || phase == .decelerating { followsPlayback = false } }
                    .onScrollTargetVisibilityChange(idType: UUID.self, threshold: 0.1) { visibleIDs = $0 }
                    .overlay {
                        if session.transcriptRows.isEmpty { ContentUnavailableView.search }
                    }
                    .overlay(alignment: .bottom) {
                        if let cue = playbackController.activeSubtitle, !visibleIDs.contains(cue.id),
                           session.filter == .all, session.searchQuery.isEmpty, session.editingSnapshot == nil {
                            Button {
                                followsPlayback = true
                                workspaceFocused = true
                                scrollTarget = cue.id
                            } label: {
                                Label(L("回到当前句 · \(TimecodeFormatter.formatDuration(milliseconds: cue.startMilliseconds))"),
                                      systemImage: "scope")
                            }
                            .buttonStyle(.borderedProminent).padding(.bottom, 10)
                        }
                    }
                    .onChange(of: playbackController.activeSubtitle?.id) { _, id in
                        if followsPlayback, session.searchQuery.isEmpty, session.filter == .all, session.editingSnapshot == nil {
                            scrollTarget = id
                        }
                    }
                    .onChange(of: scrollTarget) { _, id in
                        guard let id else { return }
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                        scrollTarget = nil
                    }
                }
            }
        }
    }

    private func deleteCue(_ cue: SubtitleCue) {
        do {
            var updated = item
            try updated.deleteSubtitles(comparedTo: [cue])
            try session.saveChanges(updated, comparedTo: item, onCommit: onCommit)
        } catch { session.errorMessage = error.localizedDescription }
    }
}
#endif
