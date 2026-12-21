#if os(iOS)
import AVKit
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VoxlineCore
import VoxlineMedia

struct IOSMediaDetailView: View {
    let library: IOSTaskLibrary
    let taskID: UUID
    let mediaID: UUID

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var followsPlayback = true
    @State private var session: ProofreadingSession
    @State private var playback = MediaPlaybackController()
    @State private var importingMedia = false
    @State private var importingPhotoVideo = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var photoLoadTask: Task<Void, Never>?
    @State private var uncommittedPhotoURL: URL?
    @State private var association: IOSMediaAssociationCandidate?
    @State private var localAssociationRevision = 0
    @State private var showingOffset = false
    @State private var structureState = SubtitleStructureState()
    @State private var sharingFile: TemporaryExportFile?
    @State private var fileOperation: Task<Void, Never>?
    @State private var showingEmbedding = false
    @State private var showingBurnIn = false
    @State private var importState = SubtitleImportState()

    init(library: IOSTaskLibrary, taskID: UUID, mediaID: UUID) {
        self.library = library; self.taskID = taskID; self.mediaID = mediaID
        let item = library.task(taskID)?.items.first { $0.id == mediaID }
        _session = State(initialValue: ProofreadingSession(previewKind: item?.cues.contains(where: \.hasTranslation) == true ? .bilingual : .source))
    }

    private var task: ProcessingTask? { library.task(taskID) }
    private var item: TaskMediaItem? { library.task(taskID)?.items.first { $0.id == mediaID } }

    var body: some View {
        if let item {
            GeometryReader { geometry in
                let landscape = geometry.size.width > geometry.size.height
                let layout = landscape ? AnyLayout(HStackLayout(alignment: .top, spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                layout {
                    VStack(spacing: 0) {
                        playerSection(item, height: landscape ? max(120, geometry.size.height - 100) : min(260, geometry.size.height * 0.42))
                        HStack(spacing: 12) {
                            Picker(L("字幕预览"), selection: $session.previewKind) {
                                Text(L("原文")).tag(SRTOutputKind.source)
                                Text(L("译文")).tag(SRTOutputKind.translation)
                                Text(L("双语")).tag(SRTOutputKind.bilingual)
                            }
                            .pickerStyle(.segmented)
                            PlaybackRateMenu(playback: playback, compact: true)
                        }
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
            .navigationTitle(item.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if session.isSelecting {
                        Button(L("完成")) {
                            withAnimation(.easeInOut(duration: 0.2)) { session.isSelecting = false; session.selectedCueIDs.removeAll() }
                        }
                        .bold().accessibilityLabel(L("完成选择"))
                    } else {
                        Button {
                            guard let current = self.item else { return }
                            do { try session.undo(in: current) { try library.storage.updateItem($0, taskID: taskID, comparedTo: $1) } }
                            catch { session.errorMessage = error.localizedDescription }
                        } label: { Image(systemName: "arrow.uturn.backward") }
                            .disabled(!session.canUndo(in: item) || library.queue.taskID == taskID).accessibilityLabel(L("撤销"))
                        TranscriptionRecoveryMenu(taskID: taskID, item: item, queue: library.queue, playback: playback, session: session)
                        mediaActionMenu(item)
                    }
                }
            }
            .fileImporter(isPresented: $importingMedia, allowedContentTypes: item.kind == .video
                ? [.mpeg4Movie, .quickTimeMovie, UTType(importedAs: "com.apple.m4v-video")]
                : [.mpeg4Audio, .mp3, .wav]) { result in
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
                    let (urls, errors) = await IOSPhotoVideoLoader.importVideos(from: [picked])
                    if Task.isCancelled { ManagedMediaStore.shared.discard(urls); return }
                    if let url = urls.first, let current = self.item {
                        if let stale = uncommittedPhotoURL { ManagedMediaStore.shared.discard([stale]) }
                        uncommittedPhotoURL = url
                        association = .init(url: url, item: current)
                    } else if !errors.isEmpty {
                        session.errorMessage = errors.joined(separator: "\n")
                    }
                }
            }
            .sheet(item: $association, onDismiss: {
                if let stale = uncommittedPhotoURL {
                    ManagedMediaStore.shared.discard([stale])
                    uncommittedPhotoURL = nil
                }
            }) { candidate in
                IOSMediaAssociationSheet(candidate: candidate) { updated in
                    if updated != candidate.item { try library.storage.updateItem(updated, taskID: taskID, comparedTo: candidate.item) }
                    uncommittedPhotoURL = nil
                    library.storage.notifyMediaAssociated(taskID: taskID)
                    if MediaPlaybackController.SourceIdentity(item: updated) == MediaPlaybackController.SourceIdentity(item: candidate.item) {
                        localAssociationRevision += 1
                    }
                }
            }
            .sheet(item: $session.editingSnapshot) { _ in
                IOSSubtitleEditor(session: session) {
                    guard let current = self.item else { throw TaskValidationError.taskChanged }
                    try session.saveEditing(in: current) { try library.storage.updateItem($0, taskID: taskID, comparedTo: $1) }
                }
            }
            .sheet(isPresented: $showingOffset) {
                TimeOffsetSheet(cues: item.cues, mediaDurationMilliseconds: item.media?.durationMilliseconds) { shifted, originalCues in
                    guard var updated = self.item, updated.cues == originalCues else { throw CheckpointError.editedCue }
                    let original = updated
                    try updated.replaceSubtitles(shifted, comparedTo: originalCues)
                    try session.saveChanges(updated, comparedTo: original) { try library.storage.updateItem($0, taskID: taskID, comparedTo: $1) }
                }
            }
            .sheet(isPresented: $showingEmbedding) { SubtitleEmbeddingSheet(item: item, task: task) }
            .sheet(isPresented: $showingBurnIn) { SubtitleBurnInSheet(item: item) }
            .sheet(item: $sharingFile) { ShareActivitySheet(activityItems: [$0.url], retainedFile: $0) }
            .subtitleStructureSheets(state: structureState, item: item, session: session) { updated, original in
                try library.storage.updateItem(updated, taskID: taskID, comparedTo: original)
                session.selectedCueIDs.removeAll(); session.isSelecting = false
            }
            .confirmationDialog(L("重新翻译所选字幕？"), isPresented: Binding(get: { session.retranslatingCues != nil }, set: { if !$0 { session.retranslatingCues = nil } }), titleVisibility: .visible) {
                if let selected = session.retranslatingCues {
                    Button(L("重译")) {
                        do {
                            try library.queue.startRetranslation(taskID: taskID, mediaID: mediaID, cueIDs: selected.map(\.id))
                            session.isSelecting = false; session.selectedCueIDs.removeAll()
                        } catch { session.errorMessage = error.localizedDescription }
                    }
                }
                Button(L("取消"), role: .cancel) {}
            }
            .subtitleImportSheets(state: importState, item: item, taskID: taskID, library: library.storage, session: session) {
                try library.storage.updateItem($0, taskID: taskID, comparedTo: $1)
            }
            .errorAlert(L("无法更新“\(item.title)”的字幕"), message: $session.errorMessage)
            .task(id: MediaPlaybackController.LoadRequest(source: .init(item: item), localAssociationRevision: localAssociationRevision)) {
                await playback.loadMedia(for: item)
            }
            .onChange(of: item.cues) { _, cues in session.updateSubtitles(cues); playback.updateSubtitles(cues) }
            .onAppear { session.updateSubtitles(item.cues) }
            .task(id: session.searchQuery) { await session.refreshSearchResults() }
            .onDisappear {
                fileOperation?.cancel(); photoLoadTask?.cancel(); playback.releaseMedia()
                if let stale = uncommittedPhotoURL {
                    ManagedMediaStore.shared.discard([stale])
                    uncommittedPhotoURL = nil
                }
            }
        } else {
            ContentUnavailableView(L("媒体不存在"), systemImage: "film")
        }
    }

    @ViewBuilder
    private func playerSection(_ item: TaskMediaItem, height: CGFloat) -> some View {
        if let player = playback.player {
            ZStack(alignment: .bottom) {
                if item.kind == .video {
                    VideoPlayer(player: player).frame(height: height)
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
                    .frame(height: min(150, height))
                }
                if !playback.activeSubtitles.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(playback.activeSubtitles) { cue in
                            VStack(spacing: 2) {
                                if session.previewKind != .translation { Text(cue.sourceText).font(.subheadline.weight(.medium)) }
                                if session.previewKind != .source {
                                    if case .succeeded(let text, _) = cue.translation, cue.hasTranslation {
                                        Text(text).font(.footnote).foregroundStyle(.secondary)
                                    } else {
                                        Text(L("待更新")).font(.caption2).foregroundStyle(.orange)
                                    }
                                }
                            }
                        }
                    }
                    .multilineTextAlignment(.center).padding(.horizontal, 14).padding(.vertical, 8)
                    .nativeControlSurface(cornerRadius: 10).padding(.horizontal, 16)
                    .padding(.bottom, item.kind == .video ? 16 : 8).allowsHitTesting(false)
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
                        Button(L("导入原文字幕…")) { importState.presentation = .original }
                            .buttonStyle(.borderedProminent).controlSize(.small).disabled(library.queue.taskID == taskID || item.media == nil)
                    }
                    .padding(.vertical, 30)
                }
                let activeIDs = Set(playback.activeSubtitles.map(\.id))
                let canRetranslate = library.queue.taskID == nil && item.canRetranslate
                ForEach(session.visibleCues) { cue in
                    ProofreadingCueRow(
                        cue: cue, nextCue: session.nextCue(after: cue), session: session,
                        isActive: activeIDs.contains(cue.id),
                        canRetranslate: canRetranslate, isTaskRunning: library.queue.taskID == taskID,
                        onSeek: { followsPlayback = true; playback.seek(toMilliseconds: $0) },
                        onRetranslate: { cue in
                            do { try library.queue.startRetranslation(taskID: taskID, mediaID: mediaID, cueIDs: [cue.id]) }
                            catch { session.errorMessage = error.localizedDescription }
                        },
                        onAdjustTiming: { structureState.presentation = .timing($0) },
                        onSplit: { structureState.presentation = .splitting($0) },
                        onMerge: { structureState.presentation = .merging($0) },
                        onDelete: { deleteCues([$0], in: item) }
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
                Button { structureState.presentation = .merging(adjacent) } label: { Label(L("合并"), systemImage: "arrow.triangle.merge").font(.subheadline) }
                    .buttonStyle(.bordered).controlSize(.small).disabled(library.queue.taskID == taskID)
            }
            if item.canRetranslate {
                Button { session.retranslatingCues = item.cues.filter { session.selectedCueIDs.contains($0.id) } } label: {
                    Label(L("重译"), systemImage: "arrow.triangle.2.circlepath").font(.subheadline)
                }
                .buttonStyle(.borderedProminent).controlSize(.small).disabled(session.selectedCueIDs.isEmpty || library.queue.taskID != nil)
            }
            Button(role: .destructive) {
                deleteCues(item.cues.filter { session.selectedCueIDs.contains($0.id) }, in: item, clearSelection: true)
            } label: { Image(systemName: "trash").font(.subheadline) }
                .buttonStyle(.bordered).controlSize(.small).tint(.red)
                .disabled(session.selectedCueIDs.isEmpty || library.queue.taskID == taskID).accessibilityLabel(L("删除"))
        }
        .padding(.horizontal, 16).padding(.vertical, 10).nativeControlSurface(cornerRadius: 14)
        .padding(.horizontal, 14).padding(.bottom, 10).shadow(color: .black.opacity(0.12), radius: 8, y: 3)
    }

    private func mediaActionMenu(_ item: TaskMediaItem) -> some View {
        Menu {
            Button(L("添加字幕…"), systemImage: "plus") { structureState.insert(at: playback.currentTimeSeconds) }.disabled(library.queue.taskID == taskID)
            if !item.cues.isEmpty {
                Button(L("选择字幕…"), systemImage: "checkmark.circle") { withAnimation(.easeInOut(duration: 0.2)) { session.isSelecting = true } }
                    .disabled(library.queue.taskID == taskID)
            }
            Divider()
            SubtitleImportActions(state: importState, item: item, isDisabled: library.queue.taskID == taskID || session.editingSnapshot != nil)
            Divider()
            Menu {
                Button(L("导出原文字幕 (.srt)"), systemImage: "doc.text") { shareSRT(kind: .source, item: item) }.disabled(item.cues.isEmpty)
                Button(L("导出译文字幕 (.srt)"), systemImage: "doc.text.fill") { shareSRT(kind: .translation, item: item) }.disabled(item.cues.isEmpty)
                Button(L("导出双语字幕 (.srt)"), systemImage: "doc.on.doc") { shareSRT(kind: .bilingual, item: item) }.disabled(item.cues.isEmpty)
                if item.kind == .video {
                    Divider()
                    Button(L("内封软字幕视频 (.mp4)…"), systemImage: "captions.bubble") { showingEmbedding = true }.disabled(item.cues.isEmpty)
                    Button(L("烧录字幕视频 (.mp4)…"), systemImage: "film") { showingBurnIn = true }.disabled(item.cues.isEmpty)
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
            Button(L("整体时间偏移…"), systemImage: "clock") { showingOffset = true }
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

    private func deleteCues(_ targets: [SubtitleCue], in item: TaskMediaItem, clearSelection: Bool = false) {
        guard !targets.isEmpty else { return }
        do {
            var updated = item
            try updated.deleteSubtitles(comparedTo: targets)
            try session.saveChanges(updated, comparedTo: item) { try library.storage.updateItem($0, taskID: taskID, comparedTo: $1) }
            if clearSelection { session.selectedCueIDs.removeAll(); session.isSelecting = false }
        } catch { session.errorMessage = error.localizedDescription }
    }

    private func shareSRT(kind: SRTOutputKind, item: TaskMediaItem) {
        fileOperation?.cancel()
        fileOperation = Task {
            do {
                let file = try await IOSExportHelper.prepareSRT(for: item, kind: kind)
                try Task.checkCancellation()
                sharingFile = file
            } catch is CancellationError { return }
            catch { session.errorMessage = error.localizedDescription }
        }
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
