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
                    if !item.cues.isEmpty { subtitleButton.padding(.vertical, 8) }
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
            if !item.cues.isEmpty { subtitleButton }
            if item.kind == .video { videoButton.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent) }
            #else
            if session.isPreparing {
                Button(L("停止")) { session.cancel() }
            } else if let file = session.temporaryExport {
                Button { sharingFile = file } label: { Label(L("分享视频"), systemImage: "square.and.arrow.up") }
            } else if !session.isExporting {
                if item.kind == .video { videoButton } else { subtitleButton }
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

    private var subtitleButton: some View {
        Menu(L("导出字幕")) {
            ForEach(SubtitleFormat.allCases, id: \.self) { format in
                Button(format.title) { exportSubtitles(format) }
            }
        }.disabled(busy || session.incomplete)
    }

    private func exportSubtitles(_ format: SubtitleFormat) {
        let kind = session.kind
        exportTask = Task { @MainActor in
            defer { exportTask = nil }
            subtitleError = nil
            subtitleURL = nil
            do {
                #if os(macOS)
                let name = SubtitleExporter.suggestedFileName(mediaTitle: item.media?.fileName ?? item.title, kind: kind, format: format)
                let type = UTType(filenameExtension: format.rawValue) ?? .plainText
                guard let url = await MacExportDestinationPicker.choose(suggestedName: name, contentType: type) else { return }
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                try await SubtitleExporter.export(cues: item.cues, kind: kind, to: url, media: item.media, allowOverwrite: true, format: format)
                try Task.checkCancellation()
                subtitleURL = url
                #else
                sharingFile = try await IOSExportHelper.prepareSubtitles(for: item, kind: kind, format: format)
                #endif
            } catch is CancellationError { return }
            catch { subtitleError = error.localizedDescription }
        }
    }
}

private extension SubtitleFormat {
    var title: String {
        switch self {
        case .srt: "SRT"
        case .vtt: "WebVTT"
        case .txt: L("纯文本")
        case .md: L("带时间戳 Markdown")
        }
    }
}

struct BatchSubtitleSheet: View {
    @Environment(\.dismiss) private var dismiss
    let items: [TaskMediaItem]
    let isSelection: Bool
    @State private var selected: Set<UUID>
    @State private var kind = SRTOutputKind.source
    @State private var format = SubtitleFormat.srt
    @State private var choosing = false
    @State private var operation: Task<Void, Never>?
    @State private var completed = 0
    @State private var error: String?

    init(items: [TaskMediaItem], selection: Set<UUID>? = nil) {
        isSelection = selection != nil
        self.items = items.filter { !$0.cues.isEmpty }.map { item in
            guard let selection else { return item }
            var copy = item
            copy.cues = item.cues.filter { selection.contains($0.id) }
            return copy
        }
        _selected = State(initialValue: Set(self.items.map(\.id)))
    }

    var body: some View {
        ModalSheetScaffold(title: isSelection ? L("导出所选字幕") : L("批量导出字幕"),
                           icon: "square.and.arrow.up", width: 480) {
            VStack(alignment: .leading, spacing: 12) {
                SubtitleKindPicker(title: L("字幕类型"), selection: $kind).pickerStyle(.segmented)
                Picker(L("字幕格式"), selection: $format) {
                    ForEach(SubtitleFormat.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if !isSelection {
                    Button(selected.count == items.count ? L("取消全选") : L("全选")) {
                        selected = selected.count == items.count ? [] : Set(items.map(\.id))
                    }
                    List(items) { item in
                        Toggle(item.title, isOn: Binding(get: { selected.contains(item.id) }, set: { enabled in
                            if enabled { selected.insert(item.id) } else { selected.remove(item.id) }
                        }))
                    }.frame(minHeight: 160, maxHeight: 320)
                } else if let item = items.first {
                    Text(L("\(item.cues.count) 条字幕 · UTF-8 编码"))
                }
                if completed > 0 { Text(L("已导出 \(completed) 个文件")) }
                if let error { Text(error).foregroundStyle(.red) }
            }.padding().disabled(operation != nil)
        } footerLeading: {
            Button(operation == nil ? L("关闭") : L("停止")) {
                if let operation { operation.cancel() } else { dismiss() }
            }
        } footerTrailing: {
            Button(L("选择文件夹")) { choosing = true }.disabled(selected.isEmpty || operation != nil)
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            operation = Task {
                defer { operation = nil }
                completed = 0
                error = nil
                do {
                    let folder = try result.get()
                    let access = folder.startAccessingSecurityScopedResource()
                    defer { if access { folder.stopAccessingSecurityScopedResource() } }
                    for item in items where selected.contains(item.id) {
                        try Task.checkCancellation()
                        let name = SubtitleExporter.suggestedFileName(mediaTitle: item.media?.fileName ?? item.title,
                                                                      kind: kind, format: format)
                        var url = folder.appendingPathComponent(name)
                        var index = 1
                        while FileManager.default.fileExists(atPath: url.path) {
                            index += 1
                            url = folder.appendingPathComponent("\((name as NSString).deletingPathExtension) (\(index)).\(format.rawValue)")
                        }
                        try await SubtitleExporter.export(cues: item.cues, kind: kind, to: url, media: item.media, format: format)
                        completed += 1
                    }
                } catch is CancellationError { return }
                catch { self.error = error.localizedDescription }
            }
        }
        .interactiveDismissDisabled(operation != nil)
        .onDisappear { operation?.cancel() }
    }
}
