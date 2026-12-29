import SwiftUI
import UniformTypeIdentifiers
import VoxlineCore
import VoxlineMedia

enum MediaExportFormat: Hashable {
    case srt, embed, burn, enhance
}

struct MediaExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let item: TaskMediaItem
    private let parameters: TaskParameters?
    private let missingTranslations: Int
    private let resuming: Bool
    @State private var video: VideoExport?
    @State private var selectedKind: SRTOutputKind
    @State private var errorMessage: String?
    @State private var exportedURL: URL?
    @State private var exportTask: Task<Void, Never>?
    #if os(iOS)
    @State private var sharingFile: TemporaryExportFile?
    #endif

    init(item: TaskMediaItem, parameters: TaskParameters?, format: MediaExportFormat) {
        self.item = item
        self.parameters = parameters
        missingTranslations = item.cues.count { !$0.hasTranslation }
        resuming = false
        _selectedKind = State(initialValue: missingTranslations == 0 ? .bilingual : .source)
        _video = State(initialValue: format.videoExport(item: item, parameters: parameters))
    }

    init(resuming export: VideoExport) {
        item = export.session.item
        parameters = nil
        missingTranslations = 0
        resuming = true
        _selectedKind = State(initialValue: .source)
        _video = State(initialValue: export)
    }

    private var format: MediaExportFormat {
        switch video {
        case nil: .srt
        case .embedding: .embed
        case .burnIn(let session): session.options.enhancement == nil ? .burn : .enhance
        }
    }

    private var preparing: Bool {
        if case .burnIn(let session) = video { return session.isPreparing }
        return false
    }

    private var busy: Bool {
        preparing || video?.session.isChoosingDestination == true || video?.session.isExporting == true || exportTask != nil
    }

    var body: some View {
        ModalSheetScaffold(title: L("导出"), icon: "square.and.arrow.up", width: item.kind == .video ? 820 : 520) {
            VStack(spacing: 0) {
                if item.kind == .video && !item.cues.isEmpty && !resuming {
                    Picker(L("导出类型"), selection: Binding(get: { format }, set: { next in
                        guard next != format, !busy else { return }
                        video?.session.close()
                        video = next.videoExport(item: item, parameters: parameters)
                    })) {
                        Text(verbatim: "SRT").tag(MediaExportFormat.srt)
                        Text(L("内封")).tag(MediaExportFormat.embed)
                        Text(L("烧录")).tag(MediaExportFormat.burn)
                        Text(L("画质增强")).tag(MediaExportFormat.enhance)
                    }
                    .labelsHidden().pickerStyle(.segmented).disabled(busy)
                    .padding(.horizontal, 16).padding(.top, 12)
                }
                switch video {
                case .embedding(let session): SubtitleEmbeddingPanel(session: session)
                case .burnIn(let session):
                    @Bindable var session = session
                    if let settings = Binding($session.options.enhancement) {
                        VideoEnhancementPanel(session: session, video: settings)
                    } else {
                        SubtitleBurnInPanel(session: session)
                    }
                case nil: subtitlePanel
                }
            }
        } footerLeading: {
            #if os(macOS)
            if video == nil {
                Text(L("\(item.cues.count) 条字幕 · UTF-8 编码")).font(.caption).foregroundStyle(.secondary)
            } else if preparing {
                Button(L("停止")) { video?.session.cancel() }
                Text(L("正在准备画面…")).font(.caption)
            } else if format == .burn, let session = video?.session, session.isExporting {
                Button(L("停止")) { session.cancel() }
                Text(L("正在烧录 \(Int(session.progress * 100))%")).font(.caption)
            }
            #else
            closeButton
            #endif
        } footerTrailing: {
            #if os(macOS)
            closeButton
            exportButton.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            #else
            if preparing {
                Button(L("停止")) { video?.session.cancel() }
            } else if let file = video?.session.temporaryExport, video?.session.exportedURL != nil {
                Button { sharingFile = file } label: { Label(L("分享视频"), systemImage: "square.and.arrow.up") }
            } else if video?.session.isExporting != true {
                exportButton
            }
            #endif
        }
        #if os(iOS)
        .sheet(item: $sharingFile) { ShareActivitySheet(file: $0) }
        #endif
        .interactiveDismissDisabled(video?.session.isExporting == true)
        .onDisappear {
            exportTask?.cancel()
            if let video { VideoExportShelf.shared.dismiss(video) }
        }
    }

    @ViewBuilder private var closeButton: some View {
        if let video {
            VideoExportDismissButton(export: video).disabled(video.session.isChoosingDestination)
        } else {
            Button(L("关闭")) { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder private var exportButton: some View {
        switch video {
        case .embedding(let session):
            Button(L("导出视频")) { session.chooseDestination(session.startExport) }
                .disabled(busy || (session.selectedKind != .source && session.missingTranslationCount > 0))
        case .burnIn(let session):
            Button(L("导出视频")) { session.chooseDestination(session.startExport) }
                .disabled(busy || session.previewImage == nil)
        case nil:
            Button(L("导出 SRT 字幕"), action: exportSRT)
                .disabled(busy || item.cues.isEmpty || (selectedKind != .source && missingTranslations > 0))
        }
    }

    private var subtitlePanel: some View {
        VStack(alignment: .leading, spacing: 16) {
            SubtitleKindPicker(title: L("字幕类型"), selection: $selectedKind)
                .pickerStyle(.segmented)
                .onChange(of: selectedKind) { _, _ in exportedURL = nil; errorMessage = nil }
            if selectedKind != .source && missingTranslations > 0 {
                InlineBanner(L("有 \(missingTranslations) 条字幕缺少有效译文。请完成翻译或校对后导出，或选择原文。"), tone: .warning)
            }
            if let errorMessage { Text(errorMessage).font(.callout).foregroundStyle(.red) }
            #if os(macOS)
            if let exportedURL { ExportedMovie(url: exportedURL) }
            #else
            Text(L("\(item.cues.count) 条字幕 · UTF-8 编码")).font(.caption).foregroundStyle(.secondary)
            Spacer()
            #endif
        }
        .padding(20).disabled(busy)
    }

    private func exportSRT() {
        let kind = selectedKind
        exportTask = Task { @MainActor in
            defer { exportTask = nil }
            errorMessage = nil
            exportedURL = nil
            do {
                #if os(macOS)
                let name = SubtitleExporter.suggestedFileName(mediaTitle: item.media?.fileName ?? item.title, kind: kind)
                let type = UTType(filenameExtension: "srt") ?? .plainText
                guard let url = await MacExportDestinationPicker.choose(suggestedName: name, contentType: type) else { return }
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                try await SubtitleExporter.export(cues: item.cues, kind: kind, to: url, media: item.media, allowOverwrite: true)
                try Task.checkCancellation()
                exportedURL = url
                #else
                sharingFile = try await IOSExportHelper.prepareSRT(for: item, kind: kind)
                #endif
            } catch is CancellationError { return }
            catch { errorMessage = error.localizedDescription }
        }
    }
}

private extension MediaExportFormat {
    @MainActor func videoExport(item: TaskMediaItem, parameters: TaskParameters?) -> VideoExport? {
        switch self {
        case .srt: nil
        case .embed: .embedding(SubtitleEmbeddingSession(item: item, parameters: parameters))
        case .burn, .enhance: .burnIn(SubtitleBurnInSession(item: item, enhance: self == .enhance, parameters: parameters))
        }
    }
}
