import SwiftUI
import VoxlineCore
import VoxlineMedia
import VoxlineWorkflow

enum ProofreadingSheet: Identifiable {
    case original, translation, unmatched, offset, embedding, burnIn
    case insertion(startSeconds: Double), timing(SubtitleCue), splitting(SubtitleCue), merging([SubtitleCue])

    var id: Int {
        switch self {
        case .original: 0
        case .translation: 1
        case .unmatched: 2
        case .offset: 3
        case .embedding: 4
        case .burnIn: 5
        case .insertion: 6
        case .timing: 7
        case .splitting: 8
        case .merging: 9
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

    func body(content: Content) -> some View {
        content
            .errorAlert(L("无法更新“\(item.title)”的字幕"), message: $session.errorMessage)
            .task(id: MediaPlaybackController.LoadRequest(source: .init(item: item), localAssociationRevision: localAssociationRevision)) {
                await playback.loadMedia(for: item)
            }
            .onChange(of: item.cues) { _, cues in session.updateSubtitles(cues); playback.updateSubtitles(cues) }
            .onAppear { session.updateSubtitles(item.cues) }
            .task(id: session.searchQuery) { await session.refreshSearchResults() }
            .onDisappear { playback.releaseMedia() }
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
                case .embedding: SubtitleEmbeddingSheet(item: item, task: library.task(for: taskID))
                case .burnIn: SubtitleBurnInSheet(item: item)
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
            .confirmationDialog(session.isSelecting ? L("重新翻译所选字幕？") : L("重新翻译全部字幕？"),
                isPresented: Binding(get: { session.retranslatingCues != nil }, set: { if !$0 { session.retranslatingCues = nil } }),
                titleVisibility: .visible, presenting: session.retranslatingCues) { selected in
                Button(L("重译")) { session.retranslate(selected, taskID: taskID, mediaID: item.id, queue: queue) }
                Button(L("取消"), role: .cancel) {}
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
