import SwiftUI
import VoxlineCore
import VoxlineMedia

public struct SubtitleEmbeddingSheet: View {
    @State private var session: SubtitleEmbeddingSession

    public init(item: TaskMediaItem, task: ProcessingTask? = nil) {
        _session = State(initialValue: SubtitleEmbeddingSession(item: item, task: task))
    }

    init(session: SubtitleEmbeddingSession) { _session = State(initialValue: session) }

    private var exportDisabled: Bool {
        session.isChoosingDestination || session.isExporting || session.item.cues.isEmpty
            || (session.selectedKind != .source && session.missingTranslationCount > 0)
    }

    public var body: some View {
        ModalSheetScaffold(title: L("内封软字幕视频"), icon: "film.stack", width: 540) {
            bodyContent
        } footerLeading: {
            #if os(macOS)
            Text(L("\(session.item.cues.count) 条字幕")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            #else
            VideoExportDismissButton(export: .embedding(session))
            #endif
        } footerTrailing: {
            #if os(macOS)
            VideoExportDismissButton(export: .embedding(session)).disabled(session.isChoosingDestination)
            Button(L("导出软字幕"), action: startExport)
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(exportDisabled)
            #else
            if let exportedURL = session.exportedURL {
                ShareLink(item: exportedURL) { Image(systemName: "square.and.arrow.up") }
            }
            #endif
        }
        .interactiveDismissDisabled(session.isExporting)
        .onDisappear { VideoExportShelf.shared.dismiss(.embedding(session)) }
    }

    @ViewBuilder
    private var bodyContent: some View {
        let kindPicker = SubtitleKindPicker(title: L("字幕类型"), selection: $session.selectedKind)
        .pickerStyle(.segmented)
        .disabled(session.isExporting || session.isChoosingDestination)
        .onChange(of: session.selectedKind) { _, _ in
            session.exportedURL = nil
            session.errorMessage = nil
        }

        let notes = VStack(alignment: .leading, spacing: 4) {
            Text(L("• 软字幕无损直通音视频画面，并在 MP4 内嵌入独立字幕轨。"))
            Text(L("• 导出无需重新编码画面，耗时极短，画质零损耗。"))
            Text(L("• 支持在 QuickTime Player、VLC 等现代播放器中随时开启或关闭字幕。"))
        }
        .font(.caption).foregroundStyle(.secondary)

        #if os(macOS)
        VStack(alignment: .leading, spacing: 16) {
            kindPicker
            if session.selectedKind != .source && session.missingTranslationCount > 0 {
                InlineBanner(L("有 \(session.missingTranslationCount) 条字幕缺少有效译文。请完成翻译或校对后导出，或选择原文。"), tone: .warning)
            }
            notes
            if session.isExporting { progressView }
            if let errorMessage = session.errorMessage {
                Text(errorMessage).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            if let url = session.exportedURL { ExportedMovie(url: url) }
        }
        .padding(20)
        #else
        Form {
            Section(L("字幕类型")) {
                kindPicker
                if session.selectedKind != .source && session.missingTranslationCount > 0 {
                    Text(L("有 \(session.missingTranslationCount) 条字幕缺少有效译文。请完成翻译或校对后导出，或选择原文。"))
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Section(L("输出设置")) {
                TextField(L("输出文件名"), text: $session.fileName)
                    .disabled(session.isExporting)
                    .onChange(of: session.fileName) { _, _ in
                        session.exportedURL = nil
                        session.errorMessage = nil
                    }
                LabeledContent(L("字幕语言"), value: session.languageTag)
                LabeledContent(L("字幕条数"), value: L("\(session.item.cues.count) 条"))
            }
            Section { notes }
            if session.isExporting { Section(L("导出进度")) { progressView } }
            if let file = session.temporaryExport, session.exportedURL != nil {
                Section(L("导出成果")) {
                    Label(L("已生成软字幕视频"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    MoviePreviewButton(title: L("在播放器中预览"), file: file)
                    ShareLink(item: file.url) { Label(L("分享或存储到“文件”…"), systemImage: "square.and.arrow.up") }
                }
            }
            if let errorMessage = session.errorMessage { Section { Text(errorMessage).font(.callout).foregroundStyle(.red) } }
            if session.exportedURL == nil && !session.isExporting {
                Section {
                    Button(action: startExport) {
                        HStack { Spacer(); Text(L("开始导出内封软字幕")).fontWeight(.semibold); Spacer() }
                    }
                    .disabled(exportDisabled)
                }
            }
        }
        #endif
    }

    private var progressView: some View {
        VideoExportProgress(session: session, label: L("正在封装软字幕 \(Int(session.progress * 100))%…"))
    }

    private func startExport() {
        session.chooseDestination(session.startExport)
    }
}
