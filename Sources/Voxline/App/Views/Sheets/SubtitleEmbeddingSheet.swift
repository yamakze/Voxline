#if os(macOS)
import AppKit
#else
import AVKit
#endif
import SwiftUI
import UniformTypeIdentifiers
import VoxlineCore
import VoxlineMedia

#if os(iOS)
public typealias IOSSubtitleEmbeddingSheet = SubtitleEmbeddingSheet
#endif

public struct SubtitleEmbeddingSheet: View {
    private let itemSnapshot: TaskMediaItem
    @Environment(\.dismiss) private var dismiss
    @State private var session: SubtitleEmbeddingSession
    @State private var isChoosingDestination = false
    #if os(iOS)
    @State private var showPreviewPlayer = false
    #endif

    public init(item: TaskMediaItem, task: ProcessingTask? = nil) {
        self.itemSnapshot = item
        _session = State(initialValue: SubtitleEmbeddingSession(item: item, task: task))
    }

    private var exportDisabled: Bool {
        isChoosingDestination || session.isExporting || itemSnapshot.cues.isEmpty
            || (session.selectedKind != .source && session.missingTranslationCount > 0)
    }

    public var body: some View {
        @Bindable var session = session
        ModalSheetScaffold(title: L("内封软字幕视频"), icon: "film.stack", width: 540) {
            bodyContent(session: $session)
        } footerLeading: {
            #if os(macOS)
            Text(L("\(itemSnapshot.cues.count) 条字幕")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            #else
            Button(L("关闭")) { dismiss() }.disabled(session.isExporting)
            #endif
        } footerTrailing: {
            #if os(macOS)
            Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(session.isExporting || isChoosingDestination)
            Button(L("导出软字幕"), action: startExport)
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(exportDisabled)
            #else
            if let exportedURL = session.exportedURL {
                ShareLink(item: exportedURL) { Image(systemName: "square.and.arrow.up") }
            }
            #endif
        }
        #if os(iOS)
        .sheet(isPresented: $showPreviewPlayer) {
            if let exportedURL = session.exportedURL {
                IOSExportVideoPreview(url: exportedURL, retainedFile: session.temporaryExport)
            }
        }
        .onDisappear { session.close() }
        #else
        .onDisappear { session.cancel() }
        #endif
    }

    @ViewBuilder
    private func bodyContent(session: Bindable<SubtitleEmbeddingSession>) -> some View {
        let kindPicker = Picker(L("字幕类型"), selection: session.selectedKind) {
            Text(L("原文")).tag(SRTOutputKind.source)
            Text(L("译文")).tag(SRTOutputKind.translation)
            Text(L("双语")).tag(SRTOutputKind.bilingual)
        }
        .pickerStyle(.segmented)
        .disabled(self.session.isExporting || isChoosingDestination)
        .onChange(of: self.session.selectedKind) { _, _ in
            self.session.exportedURL = nil
            self.session.errorMessage = nil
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
            if self.session.selectedKind != .source && self.session.missingTranslationCount > 0 {
                InlineBanner(L("有 \(self.session.missingTranslationCount) 条字幕缺少有效译文。请完成翻译或校对后导出，或选择原文。"), tone: .warning)
            }
            notes
            if self.session.isExporting { progressView }
            if let errorMessage = self.session.errorMessage {
                Text(errorMessage).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            if let exportedURL = self.session.exportedURL {
                HStack {
                    Label(L("已导出：\(exportedURL.lastPathComponent)"), systemImage: "checkmark.circle.fill")
                        .font(.callout).foregroundStyle(.green)
                    Spacer()
                    Button(L("在 Finder 中显示")) { NSWorkspace.shared.activateFileViewerSelecting([exportedURL]) }.controlSize(.small)
                }
            }
        }
        .padding(20)
        #else
        Form {
            Section(L("字幕类型")) {
                kindPicker
                if self.session.selectedKind != .source && self.session.missingTranslationCount > 0 {
                    Text(L("有 \(self.session.missingTranslationCount) 条字幕缺少有效译文。请完成翻译或校对后导出，或选择原文。"))
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Section(L("输出设置")) {
                TextField(L("输出文件名"), text: session.fileName)
                    .disabled(self.session.isExporting)
                    .onChange(of: self.session.fileName) { _, _ in
                        self.session.exportedURL = nil
                        self.session.errorMessage = nil
                    }
                LabeledContent(L("字幕语言"), value: self.session.languageTag)
                LabeledContent(L("字幕条数"), value: L("\(itemSnapshot.cues.count) 条"))
            }
            Section { notes }
            if self.session.isExporting { Section(L("导出进度")) { progressView } }
            if let exportedURL = self.session.exportedURL {
                Section(L("导出成果")) {
                    Label(L("已生成软字幕视频"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Button { showPreviewPlayer = true } label: { Label(L("在播放器中预览"), systemImage: "play.circle") }
                    ShareLink(item: exportedURL) { Label(L("分享或存储到“文件”…"), systemImage: "square.and.arrow.up") }
                }
            }
            if let errorMessage = self.session.errorMessage { Section { Text(errorMessage).font(.callout).foregroundStyle(.red) } }
            if self.session.exportedURL == nil && !self.session.isExporting {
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
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: session.progress)
            HStack {
                Text(L("正在封装软字幕 \(Int(session.progress * 100))%…")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L("取消")) { session.cancel() }.controlSize(.small)
            }
        }
    }

    private func startExport() {
        #if os(macOS)
        guard !session.isExporting, !isChoosingDestination else { return }
        isChoosingDestination = true
        Task { @MainActor in
            defer { isChoosingDestination = false }
            guard let url = await MacExportDestinationPicker.choose(suggestedName: session.fileName, contentType: .mpeg4Movie) else { return }
            session.startExport(to: url, accessDirectory: url, allowOverwrite: true)
        }
        #else
        do {
            let file = try TemporaryExportFile(fileName: session.fileName)
            session.startExport(to: file.url, accessDirectory: file.directory, allowOverwrite: true, temporaryFile: file)
        } catch {
            session.errorMessage = error.localizedDescription
        }
        #endif
    }
}
