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
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    private var appearance: AppearanceManager { AppearanceManager.shared }
    @Bindable private var session: ProofreadingSession
    @State private var playbackController = MediaPlaybackController()
    @FocusState private var workspaceFocused: Bool
    @State private var visiblePlaybackCueID: UUID?
    @State private var offlineCueID: UUID?
    @State private var scrollTarget: UUID?
    @State private var followsPlayback = true
    @State private var queue = TaskProcessingQueue.shared
    @FocusState private var isSearchFocused: Bool

    @State private var showSRTExportSheet = false
    @State private var showRelinkSheet = false
    @State private var localAssociationRevision = 0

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
        .modifier(ProofreadingSheets(session: session, item: item, taskID: taskID, library: .shared,
            queue: queue, playback: playbackController, localAssociationRevision: localAssociationRevision))
        .onChange(of: playbackController.errorMessage) { _, message in if playbackController.isReady, let message { session.errorMessage = message } }
        .onReceive(NotificationCenter.default.publisher(for: .localMediaAssociationsDidChange)) { notification in
            if let ids = notification.userInfo?["removedMediaIDs"] as? Set<UUID>, ids.contains(item.id), !playbackController.isPlaying {
                localAssociationRevision += 1
            }
        }
        .onAppear { workspaceFocused = true }
        .onDisappear {
            playbackController.releaseMedia()
            Task { await TaskLibrary.shared.persistPendingChanges(taskID: taskID) }
        }
        .sheet(isPresented: $showSRTExportSheet) {
            SRTExportSheet(mediaTitle: item.media?.fileName ?? item.title, cues: item.cues, media: item.media, initialKind: initialOutputKind)
        }
        .sheet(isPresented: $showRelinkSheet) {
            MediaRelinkSheet(item: item) { updated, original, _ in
                if updated != original { try onCommit(updated, original) }
                TaskLibrary.shared.notifyMediaAssociated(taskID: taskID)
                if MediaPlaybackController.SourceIdentity(item: updated) == MediaPlaybackController.SourceIdentity(item: original) {
                    localAssociationRevision += 1
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button(action: onBack) { Image(systemName: "chevron.left") }.keyboardShortcut("[").help(L("返回任务队列 (⌘[)"))
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if queue.taskID == taskID, queue.mediaID == item.id {
                Button(queue.isCancelling ? L("正在取消…") : L("取消处理")) {
                    do { try queue.cancel(mediaID: item.id) } catch { session.errorMessage = error.localizedDescription }
                }
                .keyboardShortcut(".", modifiers: [.command, .shift]).disabled(queue.isCancelling)
            }
            TranscriptionRecoveryMenu(taskID: taskID, item: item, queue: queue, playback: playbackController, session: session)
            Button(L("添加字幕…"), systemImage: "plus") { session.sheet = .insertion(startSeconds: playbackController.currentTimeSeconds) }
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
                SubtitleImportActions(session: session, item: item, isDisabled: queue.taskID == taskID || session.editingSnapshot != nil)
                Divider()
                Button(L("整体时间偏移…"), systemImage: "clock") { session.sheet = .offset }
                    .disabled(item.cues.isEmpty || session.editingSnapshot?.id != nil)
                if item.supportsRevision {
                    Button(L("术语与简报…"), systemImage: "book.pages") { session.sheet = .brief }
                        .disabled(queue.taskID == taskID || session.editingSnapshot?.id != nil)
                }
                if item.canRetranslate {
                    Button(L("选择字幕"), systemImage: "checkmark.circle") { session.isSelecting = true }
                        .disabled(session.editingSnapshot != nil || queue.taskID != nil)
                }
                Button(L("重译全部字幕…"), systemImage: "character.bubble") { session.retranslatingCues = item.cues }
                    .disabled(item.cues.isEmpty || session.editingSnapshot?.id != nil || queue.taskID != nil || !item.canRetranslate)
                if item.supportsRevision && session.flaggedCount > 0 {
                    Button(L("润色待审字幕 (\(session.flaggedCount))…"), systemImage: "sparkles") { session.polishingCues = session.flaggedCues }
                        .disabled(session.editingSnapshot?.id != nil || queue.taskID != nil || !item.canRetranslate)
                }
                Divider()
                if item.kind == .video { PlaybackQualityMenu(playback: playbackController, session: session) }
                Button(L("重新关联媒体…"), systemImage: "link.badge.plus") { showRelinkSheet = true }.disabled(queue.taskID == taskID)
            } label: { Label(L("工具"), systemImage: "ellipsis.circle") }
                .menuIndicator(.hidden).help(L("校对与媒体工具"))

            Menu {
                if !item.cues.isEmpty {
                    Section(L("字幕文件")) { Button(L("导出字幕文件…"), systemImage: "doc.text") { showSRTExportSheet = true }.keyboardShortcut("e", modifiers: [.command, .shift]) }
                }
                if item.kind == .video {
                    Button(L("视频画质增强"), systemImage: "wand.and.stars") { session.sheet = .enhance }
                    if !item.cues.isEmpty {
                        Section(L("视频内嵌")) {
                            Button(L("内封软字幕…"), systemImage: "captions.bubble") { session.sheet = .embedding }.keyboardShortcut("e", modifiers: [.command, .option])
                            Button(L("烧录硬字幕…"), systemImage: "film.stack") { session.sheet = .burnIn }.keyboardShortcut("b", modifiers: [.command, .shift])
                        }
                    }
                }
            } label: { Label(L("导出"), systemImage: "square.and.arrow.up") }
                .menuIndicator(.hidden)
                .disabled((item.cues.isEmpty && item.kind != .video) || session.editingSnapshot?.id != nil)
                .help(L("导出字幕或视频"))
        }
    }

    private var quickTimePlayerPane: some View {
        ZStack(alignment: appearance.playerPosition == .top ? .top : .bottom) {
            if let player = playbackController.player, playbackController.isReady {
                NativeVideoPlayer(player: player, pausedFrame: playbackController.pausedVideoFrame?.image,
                                  isVideo: item.kind == .video, playback: playbackController, session: session)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black, ignoresSafeAreaEdges: [])
                if item.kind == .audio {
                    VStack(spacing: 12) {
                        Image(systemName: "waveform").font(.system(size: 44, weight: .light))
                            .foregroundStyle(.white.opacity(0.85)).accessibilityHidden(true)
                        Text(item.title).font(.title3.bold()).lineLimit(2)
                        if let media = item.media { Text(L("音轨 \(media.audioTrackID)")).font(.caption) }
                    }
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background {
                        RadialGradient(colors: [appearance.accentColor.opacity(0.32), .clear],
                                       center: .center, startRadius: 0, endRadius: 260)
                    }
                    .padding(.bottom, 56)
                    .allowsHitTesting(false)
                    if !playbackController.activeSubtitles.isEmpty {
                        activeSubtitleOverlay
                    }
                }
            } else {
                mediaUnavailablePlaceholder
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                            CloudOriginalDownload(item: item, error: $session.errorMessage)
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
        PlayerSubtitleOverlayView(cues: playbackController.activeSubtitles, previewKind: session.previewKind,
                                  horizontalInset: 24, edgeInset: appearance.playerPosition == .top ? 20 : 56)
            .transition(reduceMotion ? .identity : .opacity)
    }

    private var cueCommands: CueCommands {
        let player = playbackController
        let active = player.isReady ? player.activeSubtitle : nil
        let currentID = player.isReady ? active?.id : offlineCueID
        let current = player.isReady && session.filter == .all && session.searchQuery.isEmpty
            ? active : currentID.flatMap { id in session.visibleCues.first { $0.id == id } }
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
            loop: player.isReady ? (player.loopedCue ?? active).map { cue in { player.setLoop(player.loopedCue == nil ? cue : nil) } } : nil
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
            if session.isSelecting {
                Button(session.selectedCueIDs.count == session.visibleCues.count ? L("取消全选") : L("全选")) {
                    session.toggleVisibleSelection()
                }
                SelectedTranslationActions(session: session, item: item).disabled(queue.taskID != nil)
                Button(L("完成")) { session.endSelection() }
            } else {
                let filter = ProofreadingFilter(session: session)
                Menu {
                    filter.pickerStyle(.inline).labelsHidden()
                } label: {
                    Text(filter.currentLabel)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .foregroundStyle(session.filter == .all ? Color.primary.opacity(0.74) : Color.accentColor)
                .disabled(session.editingSnapshot != nil)
            }
        }
        .font(.caption.monospacedDigit()).foregroundStyle(Color.primary.opacity(0.74))
        .padding(.horizontal, 16).padding(.vertical, 6)
    }

    private var podcastsTranscriptPane: some View {
        let hasWallpaper = !reduceTransparency && WorkspaceListSurface.hasWallpaper()
        let searchFill = hasWallpaper
            ? (colorScheme == .dark ? Color.black.opacity(0.24) : Color.white.opacity(0.52))
            : Color(nsColor: .controlBackgroundColor)
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                SubtitleKindPicker(title: L("模式"), selection: $session.previewKind)
                    .labelsHidden().pickerStyle(.segmented).frame(width: 170)
                Button { session.readingMode.toggle(); workspaceFocused = true } label: {
                    Image(systemName: session.readingMode ? "text.alignleft" : "textformat.size.larger")
                }
                .buttonStyle(.plain).help(session.readingMode ? L("双语校对布局") : L("沉浸跟读布局"))
                .disabled(session.editingSnapshot != nil)
                let loop = cueCommands.loop
                Button { loop?() } label: {
                    Image(systemName: "repeat.1")
                        .foregroundStyle(playbackController.loopedCue == nil ? Color.secondary : Color.accentColor)
                }
                .buttonStyle(.plain).help(L("切换单句循环"))
                .disabled(loop == nil)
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
                .background(searchFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(isSearchFocused ? Color.accentColor : Color.primary.opacity(0.10), lineWidth: 1))
                .frame(maxWidth: 200).disabled(session.editingSnapshot != nil)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background {
                if reduceTransparency {
                    Color.voxlineControlBackground
                } else if hasWallpaper {
                    // Keep the wallpaper sharp behind transcript controls instead of smearing it with material blur.
                    WorkspaceListSurface.wallpaperVeil(for: colorScheme, emphasis: true)
                } else {
                    Rectangle().fill(.regularMaterial)
                }
            }
            .overlay(alignment: .bottom) { Rectangle().fill(Color(nsColor: .separatorColor).opacity(0.4)).frame(height: 1) }

            VStack(spacing: 0) {
                transcriptSummary
                if item.cues.isEmpty {
                    ContentUnavailableView {
                        Label(L("暂无逐句字幕"), systemImage: "quote.bubble")
                    } description: {
                        Text(L("原文字幕未就绪"))
                    } actions: {
                        Button(L("导入原文字幕…")) { session.sheet = .original }
                            .buttonStyle(.borderedProminent).disabled(queue.taskID == taskID || item.media == nil)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        let playbackCueID = playbackController.activeSubtitle?.id
                        let activeIDs = Set(playbackController.activeSubtitles.map(\.id))
                        let canRetranslate = queue.taskID == nil && item.canRetranslate
                        ScrollView {
                            LazyVStack(spacing: appearance.cueDensity.rowSpacing(readingMode: session.readingMode)) {
                                ForEach(session.visibleCues) { cue in
                                    ProofreadingCueRow(
                                        cue: cue, session: session,
                                        isActive: playbackController.isReady ? activeIDs.contains(cue.id) : offlineCueID == cue.id,
                                        isPast: cue.endMilliseconds <= playbackController.completedSubtitleEndMilliseconds,
                                        canRetranslate: canRetranslate, isTaskRunning: queue.taskID == taskID,
                                        onSeek: { _ in workspaceFocused = true; selectCue(cue) },
                                        onRetranslate: { session.retranslate([$0], taskID: taskID, mediaID: item.id, queue: queue) },
                                        onPolish: item.supportsRevision ? { session.retranslate([$0], taskID: taskID, mediaID: item.id, queue: queue, mode: .polish) } : nil,
                                        onSaveEdit: { saveEdit() },
                                        onDelete: { session.delete([$0], in: item, onCommit: onCommit) }
                                    )
                                    .background {
                                        if cue.id == playbackCueID {
                                            Color.clear
                                                .onScrollVisibilityChange(threshold: 0.1) { visible in
                                                    if visible {
                                                        visiblePlaybackCueID = cue.id
                                                    } else if visiblePlaybackCueID == cue.id {
                                                        visiblePlaybackCueID = nil
                                                    }
                                                }
                                                .onDisappear {
                                                    if visiblePlaybackCueID == cue.id { visiblePlaybackCueID = nil }
                                                }
                                        }
                                    }
                                }
                            }
                            .padding(.vertical, 18).padding(.horizontal, 10)
                        }
                        .onScrollPhaseChange { _, phase in if phase == .tracking || phase == .interacting || phase == .decelerating { followsPlayback = false } }
                        .overlay {
                            if session.visibleCues.isEmpty { ContentUnavailableView.search }
                        }
                        .overlay(alignment: .bottom) {
                            if let cue = playbackController.activeSubtitle, visiblePlaybackCueID != cue.id,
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
            .background {
                if hasWallpaper {
                    WorkspaceListSurface.wallpaperVeil(for: colorScheme)
                }
            }
        }
    }
}
#endif
