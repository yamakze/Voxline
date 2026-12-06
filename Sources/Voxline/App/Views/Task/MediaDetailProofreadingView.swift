#if os(macOS)
import VoxlineWorkflow
import SwiftUI
import AVKit
import Observation
import VoxlineCore
import VoxlineMedia

public struct MediaDetailProofreadingView: View {
    let taskID: UUID
    let initialOutputKind: SRTOutputKind
    let item: TaskMediaItem
    let onCommit: (TaskMediaItem, TaskMediaItem) throws -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable private var session: ProofreadingSession
    @State private var playbackController = MediaPlaybackController()
    @State private var followsPlayback = true
    @State private var queue = TaskProcessingQueue.shared
    @FocusState private var isSearchFocused: Bool

    // Sheets
    @State private var showTimeOffsetSheet = false
    @State private var showSRTExportSheet = false
    @State private var showEmbeddingSheet = false
    @State private var showBurnInSheet = false
    @State private var showRelinkSheet = false
    @State private var localAssociationRevision = 0
    @State private var importState = SubtitleImportState()
    @State private var structureState = SubtitleStructureState()

    public var onBack: (() -> Void)?

    init(taskID: UUID, initialOutputKind: SRTOutputKind, item: TaskMediaItem, session: ProofreadingSession, onCommit: @escaping (TaskMediaItem, TaskMediaItem) throws -> Void, onBack: (() -> Void)? = nil) {
        self.taskID = taskID
        self.initialOutputKind = initialOutputKind
        self.item = item
        self.onCommit = onCommit
        self.onBack = onBack
        self.session = session
    }

    public var body: some View {
        HSplitView {
            // Left Column: QuickTime Player with Floating Glass Capsule Controls
            quickTimePlayerPane
                .frame(minWidth: 440, idealWidth: 540)
                .frame(maxHeight: .infinity)

            // Right Column: Apple Podcasts Lyrics/Transcript Stream
            podcastsTranscriptPane
                .frame(minWidth: 460, idealWidth: 580)
                .frame(maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusedSceneValue(\.findSubtitle, { isSearchFocused = true })
        .toolbar {
            if let onBack {
                ToolbarItem(placement: .navigation) {
                    Button(action: onBack) {
                        Image(systemName: "chevron.left")
                    }
                    .help(String(localized: "返回任务队列", bundle: appLocalizationBundle))
                }
            }

            ToolbarItem(placement: .principal) {
                Text(item.title)
                    .font(.headline)
                    .lineLimit(1)
            }

            ToolbarItemGroup(placement: .primaryAction) {
                if queue.taskID == taskID, queue.mediaID == item.id {
                    ProofreadingQueueProgressLabel(queue: queue)
                    Button(queue.isCancelling ? String(localized: "正在取消…", bundle: appLocalizationBundle) : String(localized: "取消处理", bundle: appLocalizationBundle)) {
                        do { try queue.cancel(mediaID: item.id) }
                        catch { session.errorMessage = error.localizedDescription }
                    }
                    .disabled(queue.isCancelling)
                }

                Button(String(localized: "添加字幕…", bundle: appLocalizationBundle), systemImage: "plus") {
                    structureState.insert(at: playbackController.currentTimeSeconds)
                }
                .disabled(queue.taskID != nil || session.editingSnapshot?.id != nil)
                .help(String(localized: "添加字幕", bundle: appLocalizationBundle))

                if session.editingSnapshot == nil {
                    Button(String(localized: "撤销", bundle: appLocalizationBundle), systemImage: "arrow.uturn.backward") {
                        do {
                            try session.undo(in: item, onCommit: onCommit)
                        } catch {
                            session.errorMessage = error.localizedDescription
                        }
                    }
                    .disabled(!session.canUndo(in: item) || queue.taskID != nil)
                    .keyboardShortcut("z", modifiers: [.command])
                    .help(String(localized: "撤销最近一次编辑 (⌘Z)", bundle: appLocalizationBundle))
                } else {
                    Button(String(localized: "撤销", bundle: appLocalizationBundle), systemImage: "arrow.uturn.backward") {}
                        .disabled(true)
                }

                Menu {
                    SubtitleImportActions(state: importState, item: item,
                        isDisabled: queue.taskID != nil || session.editingSnapshot != nil)

                    Divider()

                    Button(String(localized: "整体时间偏移…", bundle: appLocalizationBundle), systemImage: "clock") {
                        showTimeOffsetSheet = true
                    }
                    .disabled(item.cues.isEmpty || session.editingSnapshot?.id != nil)

                    Button(String(localized: "重译全部字幕…", bundle: appLocalizationBundle), systemImage: "character.bubble") {
                        session.retranslatingCues = item.cues
                    }
                    .disabled(item.cues.isEmpty || session.editingSnapshot?.id != nil || queue.taskID != nil)

                    Divider()

                    Button(String(localized: "重新关联媒体…", bundle: appLocalizationBundle), systemImage: "link.badge.plus") {
                        showRelinkSheet = true
                    }
                    .disabled(queue.taskID != nil)
                } label: {
                    Label(String(localized: "工具", bundle: appLocalizationBundle), systemImage: "ellipsis.circle")
                }
                .menuIndicator(.hidden)
                .help(String(localized: "校对与媒体工具", bundle: appLocalizationBundle))

                Menu {
                    Section(String(localized: "字幕文件", bundle: appLocalizationBundle)) {
                        Button {
                            showSRTExportSheet = true
                        } label: {
                            Label(String(localized: "导出字幕文件…", bundle: appLocalizationBundle), systemImage: "doc.text")
                        }
                    }

                    if item.kind == .video {
                        Section(String(localized: "视频内嵌", bundle: appLocalizationBundle)) {
                            Button {
                                showEmbeddingSheet = true
                            } label: {
                                Label(String(localized: "内封软字幕…", bundle: appLocalizationBundle), systemImage: "captions.bubble")
                            }

                            Button {
                                showBurnInSheet = true
                            } label: {
                                Label(String(localized: "烧录硬字幕…", bundle: appLocalizationBundle), systemImage: "film.stack")
                            }
                        }
                    }
                } label: {
                    Label(String(localized: "导出", bundle: appLocalizationBundle), systemImage: "square.and.arrow.up")
                }
                .menuIndicator(.hidden)
                .disabled(item.cues.isEmpty || session.editingSnapshot?.id != nil)
                .help(String(localized: "导出字幕或包含字幕的媒体文件", bundle: appLocalizationBundle))
            }
        }
        .alert(String(localized: "无法完成操作", bundle: appLocalizationBundle), isPresented: Binding(
            get: { session.errorMessage != nil }, set: { if !$0 { session.errorMessage = nil } }
        )) {
            Button(String(localized: "好", bundle: appLocalizationBundle), role: .cancel) { session.errorMessage = nil }
        } message: { Text(session.errorMessage ?? "") }
        .task(id: MediaPlaybackController.LoadRequest(source: .init(item: item), localAssociationRevision: localAssociationRevision)) {
            await playbackController.loadMedia(for: item)
        }
        .onChange(of: item.cues) { _, cues in
            session.updateSubtitles(cues)
            playbackController.updateSubtitles(cues)
        }
        .onChange(of: playbackController.errorMessage) { _, message in
            if playbackController.isReady, let message { session.errorMessage = message }
        }
        .onAppear { session.updateSubtitles(item.cues) }
        .task(id: session.searchQuery) { await session.refreshSearchResults() }
        .onDisappear {
            playbackController.releaseMedia()
        }
        .sheet(isPresented: $showTimeOffsetSheet) {
            TimeOffsetSheet(
                cues: item.cues,
                mediaDurationMilliseconds: item.media?.durationMilliseconds
            ) { shifted, originalCues in
                guard item.cues == originalCues else { throw CheckpointError.editedCue }
                var updated = item
                try updated.replaceSubtitles(shifted, comparedTo: originalCues)
                try session.saveChanges(updated, comparedTo: item, onCommit: onCommit)
            }
        }
        .sheet(isPresented: $showSRTExportSheet) {
            SRTExportSheet(
                mediaTitle: item.media?.fileName ?? item.title,
                cues: item.cues, media: item.media, initialKind: initialOutputKind
            )
        }
        .sheet(isPresented: $showEmbeddingSheet) {
            SubtitleEmbeddingSheet(item: item, task: TaskLibrary.shared.task(for: taskID))
        }
        .sheet(isPresented: $showBurnInSheet) { SubtitleBurnInSheet(item: item) }
        .sheet(isPresented: $showRelinkSheet) {
            MediaRelinkSheet(item: item) { updated, original in
                if updated != original {
                    try onCommit(updated, original)
                }
                TaskLibrary.shared.notifyMediaAssociated(taskID: taskID)
                if MediaPlaybackController.SourceIdentity(item: updated) == MediaPlaybackController.SourceIdentity(item: original) {
                    localAssociationRevision += 1
                }
            }
        }
        .subtitleImportSheets(state: importState, item: item, taskID: taskID,
            library: TaskLibrary.shared, session: session, onCommit: onCommit)
        .subtitleStructureSheets(state: structureState, item: item, session: session, onCommit: onCommit)
        .confirmationDialog(String(localized: "重新翻译全部字幕？", bundle: appLocalizationBundle),
                            isPresented: Binding(get: { session.retranslatingCues != nil }, set: { if !$0 { session.retranslatingCues = nil } }), titleVisibility: .visible) {
            if let selected = session.retranslatingCues {
                Button(String(localized: "重新翻译", bundle: appLocalizationBundle)) {
                    do { try queue.startRetranslation(taskID: taskID, mediaID: item.id, cueIDs: selected.map(\.id)) }
                    catch { session.errorMessage = error.localizedDescription }
                }
            }
            Button(String(localized: "取消", bundle: appLocalizationBundle), role: .cancel) {}
        }

    }

    private func translationStatus(for cue: SubtitleCue) -> String {
        if case .failed = cue.translation { return String(localized: "翻译失败", bundle: appLocalizationBundle) }
        return String(localized: "未翻译", bundle: appLocalizationBundle)
    }

    // MARK: - QuickTime Player Pane (with Docked Controls)
    private var quickTimePlayerPane: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                // Video or Audio Canvas
                Group {
                if let player = playbackController.player, playbackController.isReady {
                    if item.kind == .video {
                        NativeVideoPlayer(player: player, pausedFrame: playbackController.pausedVideoFrame?.image)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.black, ignoresSafeAreaEdges: [])
                    } else {
                        // Podcasts Audio artwork style
                        ZStack {
                            Color(nsColor: .windowBackgroundColor)
                            VStack(spacing: 14) {
                                ZStack {
                                    Circle()
                                        .fill(LinearGradient(colors: [.purple.opacity(0.8), .blue.opacity(0.8)], startPoint: .topLeading, endPoint: .bottomTrailing))
                                        .frame(width: 140, height: 140)
                                        .shadow(color: .purple.opacity(0.3), radius: 20, y: 10)
                                    Image(systemName: "waveform")
                                        .font(.system(size: 60, weight: .light))
                                        .foregroundStyle(.white)
                                }
                                Text(item.title)
                                    .font(.title3.bold())
                                Text(String(localized: "本地原生音频 · 逐句同步", bundle: appLocalizationBundle))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    // Loading and actual media failures
                    ZStack {
                        Color.black.opacity(0.9)
                        VStack(spacing: 12) {
                            if playbackController.isLoading {
                                ProgressView(String(localized: "正在加载媒体…", bundle: appLocalizationBundle))
                                    .foregroundStyle(.white)
                            } else {
                                Image(systemName: item.kind == .video ? "video.badge.plus" : "waveform.badge.plus")
                                    .font(.system(size: 48))
                                    .foregroundStyle(.white.opacity(0.6))
                                Text(item.media == nil ? String(localized: "媒体待关联", bundle: appLocalizationBundle) : String(localized: "无法播放媒体", bundle: appLocalizationBundle))
                                    .font(.headline).foregroundStyle(.white)
                                Text(playbackController.errorMessage ?? String(localized: "本地媒体文件已移动或无法访问。", bundle: appLocalizationBundle))
                                    .font(.caption).foregroundStyle(.white.opacity(0.7))
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 24)

                                HStack {
                                    Button(String(localized: "重新关联", bundle: appLocalizationBundle), systemImage: "link") { showRelinkSheet = true }
                                    if item.media != nil {
                                        if TaskSyncCoordinator.shared.originalMediaState(for: item) == .notDownloaded,
                                           let identity = item.media,
                                           let cloudURL = try? TaskSyncCoordinator.shared.originalMediaURL(for: identity) {
                                            Button(String(localized: "下载", bundle: appLocalizationBundle), systemImage: "icloud.and.arrow.down") {
                                                do { try TaskSyncCoordinator.shared.requestDownload(cloudURL) }
                                                catch { session.errorMessage = error.localizedDescription }
                                            }
                                        }
                                        Button(String(localized: "重试播放", bundle: appLocalizationBundle), systemImage: "arrow.clockwise") {
                                            Task { await playbackController.loadMedia(for: item) }
                                        }
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            // Top Media Metadata Pill (Native Floating HUD)
            VStack {
                HStack(spacing: 8) {
                    Label(item.kind == .video ? String(localized: "视频", bundle: appLocalizationBundle) : String(localized: "音频", bundle: appLocalizationBundle), systemImage: item.kind == .video ? "film" : "waveform")
                    if let media = item.media {
                        Text(TimecodeFormatter.formatDuration(milliseconds: media.durationMilliseconds))
                            .font(.caption2.monospacedDigit())
                        Text(String(localized: "轨 \(media.audioTrackID)", bundle: appLocalizationBundle))
                    }
                    Text(String(localized: "\(item.cues.count) 句字幕", bundle: appLocalizationBundle))
                    MediaStatusBadge(status: item.status)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .liquidGlassCapsule()
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)

                Spacer()
            }

            // Active Subtitle HUD Overlay (QuickTime cinema subtitle overlay)
            if playbackController.isReady, !playbackController.activeSubtitles.isEmpty {
                VStack(spacing: 8) {
                    ForEach(playbackController.activeSubtitles) { activeCue in
                        VStack(spacing: 3) {
                            switch session.previewKind {
                            case .source:
                                Text(activeCue.sourceText)
                                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.white)
                            case .translation:
                                if case .succeeded(let trans, _) = activeCue.translation {
                                    Text(trans)
                                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                                        .foregroundStyle(.white)
                                } else {
                                    Text(translationStatus(for: activeCue))
                                        .font(.caption).foregroundStyle(.orange)
                                }
                            case .bilingual:
                                Text(activeCue.sourceText)
                                    .font(.system(size: 13, weight: .medium, design: .rounded))
                                    .foregroundStyle(.white.opacity(0.85))
                                if case .succeeded(let trans, _) = activeCue.translation {
                                    Text(trans)
                                        .font(.system(size: 16, weight: .bold, design: .rounded))
                                        .foregroundStyle(Color(red: 1.0, green: 0.82, blue: 0.35))
                                } else {
                                    Text(translationStatus(for: activeCue))
                                        .font(.caption).foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .subtitleOverlaySurface()
                .padding(.bottom, 20)
                .padding(.horizontal, 24)
                .transition(reduceMotion ? .identity : .opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)

        // Dedicated docked player control bar
        ProofreadingPlayerControls(playback: playbackController, style: .docked)
    }
    }

    // MARK: - Apple Podcasts Lyrics/Transcript Pane
    private var podcastsTranscriptPane: some View {
        VStack(spacing: 0) {
            // Transcript Controls Toolbar (Podcasts style)
            HStack(spacing: 12) {
                Picker(String(localized: "模式", bundle: appLocalizationBundle), selection: $session.previewKind) {
                    Text(String(localized: "原文", bundle: appLocalizationBundle)).tag(SRTOutputKind.source)
                    Text(String(localized: "译文", bundle: appLocalizationBundle)).tag(SRTOutputKind.translation)
                    Text(String(localized: "双语", bundle: appLocalizationBundle)).tag(SRTOutputKind.bilingual)
                }
                .pickerStyle(.segmented)
                .frame(width: 180)

                Spacer()

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(String(localized: "在字幕中搜索…", bundle: appLocalizationBundle), text: $session.searchQuery)
                        .focused($isSearchFocused)
                        .textFieldStyle(.plain)
                        .font(.caption)
                    if !session.searchQuery.isEmpty {
                        Button {
                            session.searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4.5)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(isSearchFocused ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: 1)
                )
                .frame(width: 180)

            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background {
                Color(nsColor: .windowBackgroundColor).opacity(0.7)
                    .background(.regularMaterial)
            }
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor).opacity(0.4))
                    .frame(height: 1)
            }

            // Lyrics / Transcript Stream with Focus Centering
            if item.cues.isEmpty {
                ContentUnavailableView {
                    Label(String(localized: "暂无逐句字幕", bundle: appLocalizationBundle), systemImage: "quote.bubble")
                } description: {
                    Text(String(localized: "原文字幕未就绪", bundle: appLocalizationBundle))
                } actions: {
                    Button(String(localized: "导入原文字幕…", bundle: appLocalizationBundle)) {
                        importState.presentation = .original
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(queue.taskID != nil || item.media == nil)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProofreadingCueListView(
                    item: item,
                    taskID: taskID,
                    session: session,
                    playbackController: playbackController,
                    queue: queue,
                    structureState: structureState,
                    followsPlayback: $followsPlayback,
                    reduceMotion: reduceMotion,
                    onCommit: onCommit,
                    onDeleteCue: deleteCue
                )
            }
        }
    }

    private func deleteCue(_ cue: SubtitleCue) {
        do {
            var updated = item
            try updated.deleteSubtitles(comparedTo: [cue])
            try session.saveChanges(updated, comparedTo: item, onCommit: onCommit)
        } catch {
            session.errorMessage = error.localizedDescription
        }
    }

}

private struct ProofreadingQueueProgressLabel: View {
    let queue: TaskProcessingQueue

    var body: some View {
        Text(queue.progressText ?? String(localized: "处理中", bundle: appLocalizationBundle))
            .font(.caption)
    }
}

private struct ProofreadingCueListView: View {
    let item: TaskMediaItem
    let taskID: UUID
    let session: ProofreadingSession
    let playbackController: MediaPlaybackController
    let queue: TaskProcessingQueue
    let structureState: SubtitleStructureState
    @Binding var followsPlayback: Bool
    let reduceMotion: Bool
    let onCommit: (TaskMediaItem, TaskMediaItem) throws -> Void
    let onDeleteCue: (SubtitleCue) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            let activeIDs = Set(playbackController.activeSubtitles.map(\.id))
            ScrollView {
                LazyVStack(spacing: 16) {
                    ForEach(session.transcriptRows) { row in
                        let cue = row.cue
                        let isActive = activeIDs.contains(cue.id)
                        let isPast = cue.endMilliseconds <= playbackController.completedSubtitleEndMilliseconds

                        ProofreadingCueRow(
                            cue: cue,
                            nextCue: row.nextCue,
                            session: session,
                            isActive: isActive,
                            isPast: isPast,
                            canRetranslate: true,
                            isTaskRunning: queue.taskID != nil,
                            onSeek: {
                                followsPlayback = true
                                playbackController.seek(toMilliseconds: $0)
                            },
                            onRetranslate: { targetCue in
                                do { try queue.startRetranslation(taskID: taskID, mediaID: item.id, cueIDs: [targetCue.id]) }
                                catch { session.errorMessage = error.localizedDescription }
                            },
                            onSaveEdit: {
                                do { try session.saveEditing(in: item, onCommit: onCommit) }
                                catch { session.errorMessage = error.localizedDescription }
                            },
                            onAdjustTiming: { targetCue in structureState.presentation = .timing(targetCue) },
                            onSplit: { targetCue in structureState.presentation = .splitting(targetCue) },
                            onMerge: { cues in structureState.presentation = .merging(cues) },
                            onDelete: { targetCue in onDeleteCue(targetCue) }
                        )
                        .id(cue.id)
                    }
                }
                .padding(.vertical, 40)
                .padding(.horizontal, 24)
            }
            .onScrollPhaseChange { _, phase in
                if phase == .tracking || phase == .interacting || phase == .decelerating {
                    followsPlayback = false
                }
            }
            .onChange(of: playbackController.isPlaying) { _, playing in
                if playing { followsPlayback = true }
            }
            .onChange(of: playbackController.activeSubtitle?.id) { _, newActiveID in
                if let newActiveID, followsPlayback, session.searchQuery.isEmpty,
                   session.editingSnapshot == nil, !session.isSelecting {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                        proxy.scrollTo(newActiveID, anchor: .center)
                    }
                }
            }
        }
    }
}

#endif
