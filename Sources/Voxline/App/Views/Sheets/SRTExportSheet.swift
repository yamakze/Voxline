#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers
import VoxlineCore

public struct SRTExportSheet: View {
    let mediaTitle: String
    let cues: [SubtitleCue]
    let media: MediaIdentity?
    private let missingTranslationCount: Int
    @Environment(\.dismiss) private var dismiss
    @State private var selectedKind: SRTOutputKind
    @State private var errorMessage: String?
    @State private var exportedURL: URL?
    @State private var exportTask: Task<Void, Never>?

    public init(mediaTitle: String, cues: [SubtitleCue], media: MediaIdentity?, initialKind: SRTOutputKind) {
        self.mediaTitle = mediaTitle
        self.cues = cues
        self.media = media
        missingTranslationCount = cues.reduce(0) { $0 + ($1.hasTranslation ? 0 : 1) }
        _selectedKind = State(initialValue: initialKind)
    }

    public var body: some View {
        ModalSheetScaffold(title: L("导出 SRT 字幕"), icon: "square.and.arrow.up", width: 520) {
            VStack(alignment: .leading, spacing: 16) {
                Picker(L("导出类型"), selection: $selectedKind) {
                    Text(L("原文 SRT")).tag(SRTOutputKind.source)
                    Text(L("译文 SRT")).tag(SRTOutputKind.translation)
                    Text(L("双语 SRT")).tag(SRTOutputKind.bilingual)
                }
                .pickerStyle(.segmented)
                .onChange(of: selectedKind) { _, _ in exportedURL = nil; errorMessage = nil }

                if selectedKind != .source && missingTranslationCount > 0 {
                    InlineBanner(L("有 \(missingTranslationCount) 条字幕缺少有效译文。请完成翻译或校对，或选择原文 SRT。"), tone: .warning)
                }
                if let errorMessage { Text(errorMessage).font(.callout).foregroundStyle(.red) }
                if let exportedURL {
                    Label(L("已导出：\(exportedURL.lastPathComponent)"), systemImage: "checkmark.circle.fill")
                        .font(.callout).foregroundStyle(.green)
                }
            }
            .padding(20)
            .disabled(exportTask != nil)
        } footerLeading: {
            Text(L("\(cues.count) 条字幕 · UTF-8 编码")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        } footerTrailing: {
            Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(L("导出"), action: startExport)
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(exportTask != nil || cues.isEmpty || (selectedKind != .source && missingTranslationCount > 0))
        }
        .onDisappear { exportTask?.cancel() }
    }

    private func startExport() {
        guard exportTask == nil else { return }
        let suggestedName = SubtitleExporter.suggestedFileName(mediaTitle: mediaTitle, kind: selectedKind)
        let contentType = UTType(filenameExtension: "srt") ?? .plainText
        let kind = selectedKind
        exportTask = Task { @MainActor in
            defer { exportTask = nil }
            guard let url = await MacExportDestinationPicker.choose(suggestedName: suggestedName, contentType: contentType) else { return }
            errorMessage = nil
            exportedURL = nil
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                try await SubtitleExporter.export(cues: cues, kind: kind, to: url, media: media, allowOverwrite: true)
                try Task.checkCancellation()
                exportedURL = url
            } catch is CancellationError { return }
            catch { errorMessage = error.localizedDescription }
        }
    }
}
#endif
