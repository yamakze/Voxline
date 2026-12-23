#if os(iOS)
import AVKit
import PhotosUI
import SwiftUI
import UIKit
import VoxlineCore
import VoxlineMedia

struct IOSMediaDetailView: View {
    let library: IOSTaskLibrary
    let taskID: UUID
    let mediaID: UUID

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var isFullscreen: Bool { fullscreen && playback.player != nil }
    private var appearance: AppearanceManager { AppearanceManager.shared }
    @State private var fullscreen = false
    @State private var followsPlayback = true
    @State private var session: ProofreadingSession
    @State private var playback = MediaPlaybackController()
    @State private var importingMedia = false
    @State private var importingPhotoVideo = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var photoLoadTask: Task<Void, Never>?
    @State private var uncommittedPhoto: MediaImportSource?
    private struct Association: Identifiable {
        let id = UUID()
        let url: URL
        let item: TaskMediaItem
    }
    @State private var association: Association?
    @State private var localAssociationRevision = 0
    @State private var sharing = IOSExportHelper()

    init(library: IOSTaskLibrary, taskID: UUID, mediaID: UUID) {
        self.library = library; self.taskID = taskID; self.mediaID = mediaID
        let item = library.task(taskID)?.items.first { $0.id == mediaID }
        _session = State(initialValue: ProofreadingSession(previewKind: item?.cues.contains(where: \.hasTranslation) == true ? .bilingual : .source))
    }

    private func discardUncommittedPhoto() {
        if let source = uncommittedPhoto { ManagedMediaStore.shared.discard([source.url]) }
        uncommittedPhoto = nil
    }

    private func commit(_ updated: TaskMediaItem, _ original: TaskMediaItem) throws {
        try library.storage.updateItem(updated, taskID: taskID, comparedTo: original)
    }

    private var item: TaskMediaItem? { library.task(taskID)?.items.first { $0.id == mediaID } }

    var body: some View {
        if let item {
            proofreadingLayout(item)
            .navigationTitle(item.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if session.isSelecting {
                        Button(L("完成")) {
                            withAnimation(.easeInOut(duration: 0.2)) { session.endSelection() }
                        }
                        .bold().accessibilityLabel(L("完成选择"))
                    } else {
                        Button {
                            guard let current = self.item else { return }
                            do { try session.undo(in: current, onCommit: commit) }
                            catch { session.errorMessage = error.localizedDescription }
                        } label: { Image(systemName: "arrow.uturn.backward") }
                            .disabled(!session.canUndo(in: item) || library.queue.taskID == taskID).accessibilityLabel(L("撤销"))
                        TranscriptionRecoveryMenu(taskID: taskID, item: item, queue: library.queue, playback: playback, session: session)
                        mediaActionMenu(item)
                    }
                }
            }
            .toolbar(.hidden, for: .tabBar)
            .toolbar(isFullscreen ? .hidden : .visible, for: .navigationBar)
            .fileImporter(isPresented: $importingMedia, allowedContentTypes: item.kind.contentTypes) { result in
                switch result {
                case .success(let url): association = .init(url: url, item: item)
                case .failure(let error): session.errorMessage = error.localizedDescription
                }
            }
            .photosPicker(isPresented: $importingPhotoVideo, selection: $selectedPhotoItem, matching: .videos)
            .onChange(of: selectedPhotoItem) { _, picked in
                guard let picked else { return }
                selectedPhotoItem = nil
                photoLoadTask?.cancel()
                photoLoadTask = Task { @MainActor in
                    let (sources, errors) = await IOSPhotoVideoLoader.importVideos(from: [picked])
                    guard !Task.isCancelled, let current = self.item else {
                        ManagedMediaStore.shared.discard(sources.map(\.url))
                        return
                    }
                    if let source = sources.first {
                        discardUncommittedPhoto()
                        uncommittedPhoto = source
                        association = .init(url: source.url, item: current)
                    } else if !errors.isEmpty {
                        session.errorMessage = errors.joined(separator: "\n")
                    }
                }
            }
            .sheet(item: $association, onDismiss: discardUncommittedPhoto) { candidate in
                MediaRelinkSheet(item: candidate.item, initialURL: candidate.url) { updated, original, committedURL in
                    if updated != original { try commit(updated, original) }
                    if committedURL == uncommittedPhoto?.url { uncommittedPhoto = nil }
                    library.storage.notifyMediaAssociated(taskID: taskID)
                    if MediaPlaybackController.SourceIdentity(item: updated) == MediaPlaybackController.SourceIdentity(item: original) {
                        localAssociationRevision += 1
                    }
                }
            }
            .sheet(item: $session.editingSnapshot) { _ in
                IOSSubtitleEditor(session: session) {
                    guard let current = self.item else { throw TaskValidationError.taskChanged }
                    try session.saveEditing(in: current, onCommit: commit)
                }
            }
            .sheet(item: $sharing.file) { ShareActivitySheet(file: $0) }
            .modifier(ProofreadingSheets(session: session, item: item, taskID: taskID, library: library.storage,
                queue: library.queue, playback: playback, localAssociationRevision: localAssociationRevision))
            .onReceive(NotificationCenter.default.publisher(for: .localMediaAssociationsDidChange)) { notification in
                if let ids = notification.userInfo?["removedMediaIDs"] as? Set<UUID>, ids.contains(mediaID), !playback.isPlaying {
                    localAssociationRevision += 1
                }
            }
            .onDisappear {
                sharing.cancel(); photoLoadTask?.cancel()
                discardUncommittedPhoto()
            }
        } else {
            ContentUnavailableView(L("媒体不存在"), systemImage: "film")
        }
    }

    private func proofreadingLayout(_ item: TaskMediaItem) -> some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            let videoHeight = min(260, geometry.size.width * 9 / 16, geometry.size.height * 0.38)
            let layout = landscape ? AnyLayout(HStackLayout(alignment: .top, spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                VStack(spacing: 0) {
                    playerSection(item, height: landscape || isFullscreen ? nil : videoHeight)
                    HStack(spacing: 12) {
                        SubtitleKindPicker(title: L("字幕预览"), selection: $session.previewKind)
                            .pickerStyle(.segmented)
                        PlaybackRateMenu(playback: playback, compact: true)
                        if item.kind == .video, playback.player != nil {
                            Button {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { fullscreen.toggle() }
                            } label: {
                                Image(systemName: isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 44)
                            }
                            .accessibilityLabel(isFullscreen ? L("退出全屏") : L("全屏"))
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 4)
                }
                .frame(width: landscape && !isFullscreen ? geometry.size.width * 0.48 : nil)

                subtitlesList(item)
                    .safeAreaInset(edge: .bottom) {
                        if session.isSelecting {
                            selectionActionBar(item).transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .frame(width: isFullscreen ? 0 : nil, height: isFullscreen ? 0 : nil)
                    .clipped().accessibilityHidden(isFullscreen)
            }
        }
    }

    @ViewBuilder
    private func playerSection(_ item: TaskMediaItem, height: CGFloat?) -> some View {
        if let player = playback.player {
            let position = appearance.playerPosition
            ZStack(alignment: position == .top ? .top : .bottom) {
                if item.kind == .video {
                    InlineVideoSurface(player: player)
                        .frame(height: height)
                        .background(.black, ignoresSafeAreaEdges: [])
                        .contentShape(Rectangle())
                        .onTapGesture { playback.togglePlayPause() }
                        .accessibilityHidden(true)
                } else {
                    ZStack {
                        LinearGradient(colors: [.purple.opacity(0.18), .purple.opacity(0.06)], startPoint: .topLeading, endPoint: .bottomTrailing)
                        VStack(spacing: 8) {
                            Image(systemName: "waveform").font(.system(size: 32)).foregroundStyle(.purple)
                            Text(item.title).font(.headline).lineLimit(1)
                            if let media = item.media {
                                Text(L("音轨 \(media.audioTrackID) · \(String(format: "%.1fs", Double(media.durationMilliseconds) / 1000.0))"))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .padding()
                    }
                    .frame(height: min(150, height ?? 150))
                }
                if !playback.activeSubtitles.isEmpty {
                    PlayerSubtitleOverlayView(cues: playback.activeSubtitles, previewKind: session.previewKind)
                        .allowsHitTesting(false)
                        .padding(.horizontal, 16)
                        .padding(position == .top ? .top : .bottom, item.kind == .video ? 16 : 8)
                }
            }
            ProofreadingPlayerControls(playback: playback, style: .card)
        } else if playback.isLoading {
            ProgressView(L("读取本地媒体…")).frame(maxWidth: .infinity, minHeight: 140)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "film.stack").font(.largeTitle).foregroundStyle(.secondary)
                Text(playback.errorMessage ?? L("媒体尚未关联")).font(.subheadline).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button(L("关联本地媒体")) { importingMedia = true }.buttonStyle(.borderedProminent).controlSize(.small)
                    if item.kind == .video {
                        Button(L("从相册选择")) { importingPhotoVideo = true }.buttonStyle(.bordered).controlSize(.small)
                    }
                    if item.media != nil {
                        Button(L("重试")) { localAssociationRevision += 1 }.buttonStyle(.bordered).controlSize(.small)
                    }
                }
            }
            .padding().frame(maxWidth: .infinity, minHeight: 140).background(Color.secondary.opacity(0.04))
        }
    }

    private func subtitlesList(_ item: TaskMediaItem) -> some View {
        ScrollViewReader { proxy in
            List {
                if library.queue.taskID == taskID && library.queue.mediaID == mediaID {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(library.queue.progressText ?? L("正在处理…")).font(.caption)
                        Spacer()
                        Button(library.queue.isCancelling ? L("取消中") : L("取消")) {
                            do { try library.queue.cancel(mediaID: mediaID) } catch { session.errorMessage = error.localizedDescription }
                        }
                        .buttonStyle(.bordered).controlSize(.mini).disabled(library.queue.isCancelling)
                    }
                    .padding(.vertical, 2).listRowBackground(Color.blue.opacity(0.08))
                }
                if item.cues.isEmpty {
                    VStack(spacing: 12) {
                        ContentUnavailableView(L("暂无字幕内容"), systemImage: "character.bubble")
                        Button(L("导入原文字幕…")) { session.sheet = .original }
                            .buttonStyle(.borderedProminent).controlSize(.small).disabled(library.queue.taskID == taskID || item.media == nil)
                    }
                    .padding(.vertical, 30)
                }
                let activeIDs = Set(playback.activeSubtitles.map(\.id))
                let canRetranslate = library.queue.taskID == nil && item.canRetranslate
                ForEach(session.visibleCues) { cue in
                    ProofreadingCueRow(
                        cue: cue, session: session,
                        isActive: activeIDs.contains(cue.id),
                        isPast: cue.endMilliseconds <= playback.completedSubtitleEndMilliseconds,
                        canRetranslate: canRetranslate, isTaskRunning: library.queue.taskID == taskID,
                        onSeek: { followsPlayback = true; playback.seek(toMilliseconds: $0) },
                        onRetranslate: { session.retranslate([$0], taskID: taskID, mediaID: mediaID, queue: library.queue) },
                        onDelete: { session.delete([$0], in: item, onCommit: commit) }
                    )
                    .id(cue.id)
                }
            }
            .listStyle(.plain)
            .onScrollPhaseChange { _, phase in if phase == .tracking || phase == .interacting || phase == .decelerating { followsPlayback = false } }
            .onChange(of: playback.isPlaying) { _, playing in if playing { followsPlayback = true } }
            .onChange(of: playback.activeSubtitle?.id) { _, newID in
                if let newID, playback.isPlaying, followsPlayback, session.searchQuery.isEmpty, session.editingSnapshot == nil, !session.isSelecting {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { proxy.scrollTo(newID, anchor: .center) }
                }
            }
        }
    }

    private func selectionActionBar(_ item: TaskMediaItem) -> some View {
        HStack(spacing: 12) {
            Button(session.selectedCueIDs.count == item.cues.count ? L("取消全选") : L("全选")) {
                session.selectedCueIDs = session.selectedCueIDs.count == item.cues.count ? [] : Set(item.cues.map(\.id))
            }
            .font(.subheadline)
            Text(L("已选 \(session.selectedCueIDs.count) 句")).font(.caption.bold()).foregroundStyle(.secondary)
            Spacer()
            if let adjacent = selectedAdjacentCues(in: item) {
                Button { session.sheet = .merging(adjacent) } label: { Label(L("合并"), systemImage: "arrow.triangle.merge").font(.subheadline) }
                    .buttonStyle(.bordered).controlSize(.small).disabled(library.queue.taskID == taskID)
            }
            if item.canRetranslate {
                Button { session.retranslatingCues = item.cues.filter { session.selectedCueIDs.contains($0.id) } } label: {
                    Label(L("重译"), systemImage: "arrow.triangle.2.circlepath").font(.subheadline)
                }
                .buttonStyle(.borderedProminent).controlSize(.small).disabled(session.selectedCueIDs.isEmpty || library.queue.taskID != nil)
            }
            Button(role: .destructive) {
                session.delete(item.cues.filter { session.selectedCueIDs.contains($0.id) }, in: item, onCommit: commit)
            } label: { Image(systemName: "trash").font(.subheadline) }
                .buttonStyle(.bordered).controlSize(.small).tint(.red)
                .disabled(session.selectedCueIDs.isEmpty || library.queue.taskID == taskID).accessibilityLabel(L("删除"))
        }
        .padding(.horizontal, 16).padding(.vertical, 10).nativeControlSurface(cornerRadius: 14)
        .padding(.horizontal, 14).padding(.bottom, 10).shadow(color: .black.opacity(0.12), radius: 8, y: 3)
    }

    private func mediaActionMenu(_ item: TaskMediaItem) -> some View {
        Menu {
            Button(L("添加字幕…"), systemImage: "plus") { session.sheet = .insertion(startSeconds: playback.currentTimeSeconds) }.disabled(library.queue.taskID == taskID)
            if !item.cues.isEmpty {
                Button(L("选择字幕…"), systemImage: "checkmark.circle") { withAnimation(.easeInOut(duration: 0.2)) { session.isSelecting = true } }
                    .disabled(library.queue.taskID == taskID)
            }
            Divider()
            SubtitleImportActions(session: session, item: item, isDisabled: library.queue.taskID == taskID || session.editingSnapshot != nil)
            Divider()
            Menu {
                Button(L("导出原文字幕 (.srt)"), systemImage: "doc.text") { shareSRT(kind: .source, item: item) }.disabled(item.cues.isEmpty)
                Button(L("导出译文字幕 (.srt)"), systemImage: "doc.text.fill") { shareSRT(kind: .translation, item: item) }.disabled(item.cues.isEmpty)
                Button(L("导出双语字幕 (.srt)"), systemImage: "doc.on.doc") { shareSRT(kind: .bilingual, item: item) }.disabled(item.cues.isEmpty)
                if item.kind == .video {
                    Divider()
                    Button(L("内封软字幕视频 (.mp4)…"), systemImage: "captions.bubble") { session.sheet = .embedding }.disabled(item.cues.isEmpty)
                    Button(L("烧录字幕视频 (.mp4)…"), systemImage: "film") { session.sheet = .burnIn }.disabled(item.cues.isEmpty)
                }
            } label: { Label(L("导出与分享"), systemImage: "square.and.arrow.up") }
            Divider()
            if item.canRetranslate {
                if session.hasUntranslatedCues {
                    Button(L("继续翻译"), systemImage: "character.bubble") {
                        do { try library.startTranslation(taskID: taskID, mediaID: mediaID) } catch { session.errorMessage = error.localizedDescription }
                    }
                    .disabled(library.queue.taskID != nil)
                }
                if !item.cues.isEmpty {
                    Button(L("重译全部字幕…"), systemImage: "arrow.triangle.2.circlepath") { session.retranslatingCues = item.cues }.disabled(library.queue.taskID != nil)
                }
            }
            Divider()
            Button(L("重新关联媒体…"), systemImage: "paperclip") { importingMedia = true }
            if item.kind == .video {
                Button(L("从相册关联视频…"), systemImage: "photo.on.rectangle") { importingPhotoVideo = true }
            }
            Button(L("整体时间偏移…"), systemImage: "clock") { session.sheet = .offset }
        } label: { Image(systemName: "ellipsis.circle").font(.title3) }
            .menuIndicator(.hidden).accessibilityLabel(L("媒体操作"))
    }

    private func selectedAdjacentCues(in item: TaskMediaItem) -> [SubtitleCue]? {
        guard session.selectedCueIDs.count >= 2 else { return nil }
        let indexed = item.cues.enumerated().filter { session.selectedCueIDs.contains($0.element.id) }
        guard indexed.count == session.selectedCueIDs.count, let first = indexed.first?.offset, let last = indexed.last?.offset,
              last - first + 1 == indexed.count else { return nil }
        return indexed.map(\.element)
    }

    private func shareSRT(kind: SRTOutputKind, item: TaskMediaItem) {
        sharing.share({ try await IOSExportHelper.prepareSRT(for: item, kind: kind) }) { session.errorMessage = $0 }
    }
}

private struct IOSSubtitleEditor: View {
    @Bindable var session: ProofreadingSession
    let onSave: () throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section(L("原文")) { TextEditor(text: $session.sourceDraft).frame(minHeight: 100) }
                Section(L("译文")) { TextEditor(text: $session.translationDraft).frame(minHeight: 100) }
                if let errorMessage { Section { Text(errorMessage).foregroundStyle(.red) } }
            }
            .navigationTitle(L("编辑字幕")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("取消")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("保存")) { do { try onSave(); dismiss() } catch { errorMessage = error.localizedDescription } }
                }
            }
        }
    }
}

private struct InlineVideoSurface: UIViewRepresentable {
    let player: AVPlayer

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
    }

    func makeUIView(context: Context) -> Surface { Surface() }

    func updateUIView(_ view: Surface, context: Context) {
        (view.layer as? AVPlayerLayer)?.player = player
    }
}
#endif
