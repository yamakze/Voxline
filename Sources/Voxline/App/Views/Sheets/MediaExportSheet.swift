import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import VoxlineCore
import VoxlineMedia

struct MediaExportSheet: View {
    @State var session: MediaExportSession
    var source: AVAsset?
    @State private var subtitleError: String?
    @State private var subtitleURL: URL?
    @State private var exportTask: Task<Void, Never>?
    #if os(iOS)
    @State private var sharingFile: TemporaryExportFile?
    #endif

    private var item: TaskMediaItem { session.item }
    private var busy: Bool { session.busy || exportTask != nil }

    var body: some View {
        ModalSheetScaffold(title: L("导出"), icon: "square.and.arrow.up", width: item.kind == .video ? 820 : 520) {
            VStack(spacing: 0) {
                if item.kind == .video {
                    VideoExportPanel(session: session, source: source)
                    #if os(iOS)
                    if !item.cues.isEmpty { srtButton.padding(.vertical, 8) }
                    #endif
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        SubtitleKindPicker(title: L("字幕类型"), selection: $session.kind).pickerStyle(.segmented)
                        Text(L("\(item.cues.count) 条字幕 · UTF-8 编码")).font(.caption).foregroundStyle(.secondary)
                    }.padding(20)
                }
                if session.incomplete {
                    InlineBanner(L("有 \(session.missingTranslationCount) 条字幕缺少有效译文。请完成翻译或校对后导出，或选择原文。"), tone: .warning)
                        .padding(.horizontal).padding(.bottom)
                }
                if let subtitleError { Text(subtitleError).foregroundStyle(.red).padding() }
                #if os(macOS)
                if let subtitleURL { ExportedMovie(url: subtitleURL).padding() }
                #endif
            }
            .disabled(exportTask != nil)
        } footerLeading: {
            #if os(macOS)
            if session.isPreparing { Button(L("停止")) { session.cancel() } }
            #else
            VideoExportDismissButton(export: session)
            #endif
        } footerTrailing: {
            #if os(macOS)
            VideoExportDismissButton(export: session).disabled(session.isChoosingDestination)
            if !item.cues.isEmpty { srtButton }
            if item.kind == .video { videoButton.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent) }
            #else
            if session.isPreparing {
                Button(L("停止")) { session.cancel() }
            } else if let file = session.temporaryExport {
                Button { sharingFile = file } label: { Label(L("分享视频"), systemImage: "square.and.arrow.up") }
            } else if !session.isExporting {
                if item.kind == .video { videoButton } else { srtButton }
            }
            #endif
        }
        #if os(iOS)
        .sheet(item: $sharingFile) { ShareActivitySheet(file: $0) }
        #endif
        .onChange(of: session.kind) { _, _ in subtitleURL = nil; subtitleError = nil }
        .interactiveDismissDisabled(session.isExporting)
        .onDisappear {
            exportTask?.cancel()
            VideoExportShelf.shared.dismiss(session)
        }
    }

    private var videoButton: some View {
        Button(L("导出视频"), action: session.chooseDestination)
            .disabled(busy || (session.incomplete && session.video.subtitles != .none)
                      || (!session.passthrough && session.previewImage == nil))
    }

    private var srtButton: some View {
        Button(L("导出 SRT 字幕"), action: exportSRT).disabled(busy || session.incomplete)
    }

    private func exportSRT() {
        let kind = session.kind
        exportTask = Task { @MainActor in
            defer { exportTask = nil }
            subtitleError = nil
            subtitleURL = nil
            do {
                #if os(macOS)
                let name = SubtitleExporter.suggestedFileName(mediaTitle: item.media?.fileName ?? item.title, kind: kind)
                let type = UTType(filenameExtension: "srt") ?? .plainText
                guard let url = await MacExportDestinationPicker.choose(suggestedName: name, contentType: type) else { return }
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                try await SubtitleExporter.export(cues: item.cues, kind: kind, to: url, media: item.media, allowOverwrite: true)
                try Task.checkCancellation()
                subtitleURL = url
                #else
                sharingFile = try await IOSExportHelper.prepareSRT(for: item, kind: kind)
                #endif
            } catch is CancellationError { return }
            catch { subtitleError = error.localizedDescription }
        }
    }
}
