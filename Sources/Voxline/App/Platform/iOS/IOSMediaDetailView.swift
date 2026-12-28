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
    @State private var followsPlayback = true
    @State private var session: ProofreadingSession
    @State private var playerCoordinator = IOSProofreadingPlayer.Coordinator()
    private var playback: MediaPlaybackController { playerCoordinator.playback }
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
                if !playerCoordinator.isFullScreen {
                    playback.releaseMedia()
                    Task { await library.storage.persistPendingChanges(taskID: taskID) }
                }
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
                    playerSection(item, height: landscape ? nil : videoHeight)
                    SubtitleKindPicker(title: L("字幕预览"), selection: $session.previewKind)
                        .pickerStyle(.segmented)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                }
                .frame(width: landscape ? geometry.size.width * 0.48 : nil)

                subtitlesList(item)
                    .safeAreaInset(edge: .bottom) {
                        if session.isSelecting {
                            selectionActionBar(item).transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
            }
        }
    }

    @ViewBuilder
    private func playerSection(_ item: TaskMediaItem, height: CGFloat?) -> some View {
        if let player = playback.player, !playback.isMediaUnavailable {
            Group {
                // Only video enters native AVKit full screen; audio stays inline.
                if item.kind == .video {
                    IOSProofreadingPlayer(player: player, coordinator: playerCoordinator, session: session)
                } else {
                    VideoPlayer(player: player) {
                        IOSPlaybackSubtitles(playback: playback, session: session)
                    }
                }
            }
            .frame(height: height)
            .task(id: ObjectIdentifier(player)) {
                guard let current = player.currentItem, let task = library.task(taskID) else { return }
                await current.publishProofreadingInfo(title: item.title, taskTitle: task.title, video: item.kind == .video)
            }
            if item.kind == .audio, let media = item.media {
                Text(L("音轨 \(media.audioTrackID) · \(playback.formattedDuration)"))
                    .font(.caption).foregroundStyle(.secondary).padding(.top, 6)
            }
        } else if playback.isLoading {
            ProgressView(L("读取本地媒体…")).frame(maxWidth: .infinity, minHeight: 140)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "film.stack").font(.largeTitle).foregroundStyle(.secondary)
                CloudOriginalDownload(item: item, error: $session.errorMessage)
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
                if session.filter != .all {
                    Button(L("显示全部字幕")) { session.filter = .all }.disabled(session.isSelecting)
                }
                if item.cues.isEmpty {
                    VStack(spacing: 12) {
                        ContentUnavailableView(L("暂无字幕内容"), systemImage: "character.bubble")
                        Button(L("导入原文字幕")) { session.sheet = .original }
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
                        onPolish: item.supportsRevision ? { session.retranslate([$0], taskID: taskID, mediaID: mediaID, queue: library.queue, mode: .polish) } : nil,
                        onDelete: { session.delete([$0], in: item, onCommit: commit) }
                    )
                    .id(cue.id)
                }
            }
            .listStyle(.plain)
            .onScrollPhaseChange { _, phase in if phase == .tracking || phase == .interacting || phase == .decelerating { followsPlayback = false } }
            .onChange(of: playback.isPlaying) { _, playing in if playing { followsPlayback = true } }
            .onChange(of: playback.activeSubtitle?.id) { _, newID in
                if let newID, playback.isPlaying, followsPlayback, session.searchQuery.isEmpty, session.filter == .all, session.editingSnapshot == nil, !session.isSelecting {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { proxy.scrollTo(newID, anchor: .center) }
                }
            }
        }
    }

    private func selectionActionBar(_ item: TaskMediaItem) -> some View {
        HStack(spacing: 12) {
            Button(session.selectedCueIDs.count == session.visibleCues.count ? L("取消全选") : L("全选")) {
                session.toggleVisibleSelection()
            }
            .font(.subheadline)
            Text(L("已选 \(session.selectedCueIDs.count) 句")).font(.caption.bold()).foregroundStyle(.secondary)
            Spacer()
            if let adjacent = selectedAdjacentCues(in: item) {
                Button { session.sheet = .merging(adjacent) } label: { Label(L("合并"), systemImage: "arrow.triangle.merge").font(.subheadline) }
                    .buttonStyle(.bordered).controlSize(.small).disabled(library.queue.taskID == taskID)
            }
            if item.canRetranslate {
                SelectedTranslationActions(session: session, item: item)
                    .labelStyle(.iconOnly).buttonStyle(.borderedProminent).controlSize(.small)
                    .disabled(library.queue.taskID != nil)
            }
            Button(role: .destructive) {
                session.delete(session.selectedCues, in: item, onCommit: commit)
            } label: { Image(systemName: "trash").font(.subheadline) }
                .buttonStyle(.bordered).controlSize(.small).tint(.red)
                .disabled(session.selectedCueIDs.isEmpty || library.queue.taskID == taskID).accessibilityLabel(L("删除"))
        }
        .padding(.horizontal, 16).padding(.vertical, 10).nativeControlSurface(cornerRadius: 14)
        .padding(.horizontal, 14).padding(.bottom, 10).shadow(color: .black.opacity(0.12), radius: 8, y: 3)
    }

    private func mediaActionMenu(_ item: TaskMediaItem) -> some View {
        Menu {
            Button(L("添加字幕"), systemImage: "plus") { session.sheet = .insertion(startSeconds: playback.currentTimeSeconds) }.disabled(library.queue.taskID == taskID)
            if !item.cues.isEmpty {
                ProofreadingFilter(session: session).pickerStyle(.menu)
                Button(L("选择字幕"), systemImage: "checkmark.circle") { withAnimation(.easeInOut(duration: 0.2)) { session.isSelecting = true } }
                    .disabled(library.queue.taskID == taskID)
            }
            Divider()
            if item.kind == .video { PlaybackQualityMenu(playback: playback, session: session) }
            SubtitleImportActions(session: session, item: item, isDisabled: library.queue.taskID == taskID || session.editingSnapshot != nil)
            Divider()
            Menu {
                if item.kind == .video {
                    Button(L("视频画质增强"), systemImage: "wand.and.stars") { session.sheet = .enhance }
                }
                if !item.cues.isEmpty {
                    Section(L("导出 SRT 字幕")) {
                        Button(L("原文"), systemImage: "doc.text") { shareSRT(kind: .source, item: item) }
                        Button(L("译文"), systemImage: "doc.text.fill") { shareSRT(kind: .translation, item: item) }
                        Button(L("双语"), systemImage: "doc.on.doc") { shareSRT(kind: .bilingual, item: item) }
                    }
                    if item.kind == .video {
                        Section(L("导出 MP4 视频")) {
                            Button(L("内封软字幕视频"), systemImage: "captions.bubble") { session.sheet = .embedding }
                            Button(L("烧录字幕视频"), systemImage: "film") { session.sheet = .burnIn }
                        }
                    }
                }
            } label: { Label(L("导出与分享"), systemImage: "square.and.arrow.up") }
            .disabled(item.cues.isEmpty && item.kind != .video)
            Divider()
            if item.canRetranslate {
                if session.hasUntranslatedCues {
                    Button(L("继续翻译"), systemImage: "character.bubble") {
                        do { try library.startTranslation(taskID: taskID, mediaID: mediaID) } catch { session.errorMessage = error.localizedDescription }
                    }
                    .disabled(library.queue.taskID != nil)
                }
                if !item.cues.isEmpty {
                    Button(L("重译全部字幕"), systemImage: "arrow.triangle.2.circlepath") { session.retranslatingCues = item.cues }.disabled(library.queue.taskID != nil)
                }
                if item.supportsRevision && session.flaggedCount > 0 {
                    Button(L("润色待审字幕 (\(session.flaggedCount))"), systemImage: "sparkles") { session.polishingCues = session.flaggedCues }.disabled(library.queue.taskID != nil)
                }
            }
            if item.supportsRevision {
                Button(L("术语与简报"), systemImage: "book.pages") { session.sheet = .brief }.disabled(library.queue.taskID == taskID)
            }
            Divider()
            Button(L("重新关联媒体"), systemImage: "paperclip") { importingMedia = true }
            if item.kind == .video {
                Button(L("从相册选择视频"), systemImage: "photo.on.rectangle") { importingPhotoVideo = true }
            }
            Button(L("整体时间偏移"), systemImage: "clock") { session.sheet = .offset }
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
#endif
