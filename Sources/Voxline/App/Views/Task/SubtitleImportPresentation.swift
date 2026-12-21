import SwiftUI
import VoxlineCore

/// Shared actions; the platforms retain their own menus and layout.
struct SubtitleImportActions: View {
    let session: ProofreadingSession
    let item: TaskMediaItem
    let isDisabled: Bool

    var body: some View {
        Section(L("字幕导入")) {
            Button(item.cues.isEmpty ? L("导入原文字幕…") : L("替换原文字幕…"), systemImage: "doc.text") {
                session.sheet = .original
            }
            .disabled(item.media == nil)
            Button(L("导入译文字幕…"), systemImage: "doc.text") { session.sheet = .translation }
                .disabled(item.cues.isEmpty)
            if let unmatched = item.unmatchedTranslationEntries, !unmatched.isEmpty {
                Button(L("继续匹配未分配译文 (\(unmatched.count))…"), systemImage: "arrow.triangle.merge") { session.sheet = .unmatched }
            }
            if item.importedSubtitleOrigin != nil {
                Button(L("改用语音识别…"), systemImage: "waveform", role: .destructive) { session.confirmingSpeechRecognition = true }
            }
        }
        .disabled(isDisabled)
    }
}
