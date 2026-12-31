import SwiftUI
import VoxlineCore

/// Shared actions; the platforms retain their own menus and layout.
struct ProofreadingMediaActions: View {
    let session: ProofreadingSession
    let item: TaskMediaItem
    let taskID: UUID
    let runningTaskID: UUID?
    let playbackReady: Bool

    var body: some View {
        let editing = session.editingSnapshot != nil
        let processing = runningTaskID == taskID
        Section(L("字幕导入")) {
            Button(item.cues.isEmpty ? L("导入原文字幕") : L("替换原文字幕"), systemImage: "doc.text") {
                session.sheet = .original
            }
            .disabled(item.media == nil)
            Button(L("导入译文字幕"), systemImage: "doc.text") { session.sheet = .translation }
                .disabled(item.cues.isEmpty)
            if let unmatched = item.unmatchedTranslationEntries, !unmatched.isEmpty {
                Button(L("继续匹配译文 (\(unmatched.count))"), systemImage: "arrow.triangle.merge") { session.sheet = .unmatched }
            }
            if item.importedSubtitleOrigin != nil {
                Button(L("改用语音识别"), systemImage: "waveform", role: .destructive) { session.confirmingSpeechRecognition = true }
            }
        }
        .disabled(processing || editing)
        Button(L("局部重新转写"), systemImage: "waveform.badge.magnifyingglass") { session.sheet = .range }
            .disabled(runningTaskID != nil || editing || !playbackReady || !item.hasSourceSubtitles)
        if item.checkpoint != nil || !item.cues.isEmpty {
            Button(L("重新转写"), systemImage: "waveform") { session.retranscribingItem = item }
                .disabled(runningTaskID != nil || editing || !playbackReady)
        }
        Divider()
        Button(L("修改历史"), systemImage: "clock.arrow.circlepath") { session.sheet = .history }
            .disabled(processing || (!session.canUndo(in: item) && !session.canRedo(in: item)))
        Button(L("查找与替换"), systemImage: "magnifyingglass") { session.sheet = .replace }
            .disabled(processing || editing || item.cues.isEmpty)
            #if os(macOS)
            .keyboardShortcut("f", modifiers: [.option, .command])
            #endif
        Button(L("整体时间偏移…"), systemImage: "clock") { session.sheet = .offset }
            .disabled(item.cues.isEmpty || editing || processing)
        if item.supportsRevision {
            Button(L("术语与简报…"), systemImage: "book.pages") { session.sheet = .brief }
                .disabled(processing || editing)
        }
        if item.canRetranslate && !item.cues.isEmpty {
            Button(L("重译全部字幕…"), systemImage: "character.bubble") { session.retranslatingCues = item.cues }
                .disabled(editing || runningTaskID != nil)
            let polishable = item.supportsRevision ? session.polishableCues : []
            if !polishable.isEmpty {
                Button(L("润色待审字幕 (\(polishable.count))…"), systemImage: "sparkles") { session.polishingCues = polishable }
                    .disabled(editing || runningTaskID != nil)
            }
        }
    }
}
