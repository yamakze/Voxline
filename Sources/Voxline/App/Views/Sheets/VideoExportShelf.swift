import SwiftUI
import VoxlineCore
import VoxlineMedia

/// Retain the original session and its frozen subtitles while its sheet is hidden.
@Observable @MainActor
final class VideoExportShelf {
    static let shared = VideoExportShelf()
    private(set) var exports: [MediaExportSession] = []

    func minimize(_ export: MediaExportSession) {
        guard !exports.contains(where: { $0.id == export.id }) else { return }
        exports.append(export)
    }

    func dismiss(_ export: MediaExportSession) {
        if export.isExporting { minimize(export) }
        else if !exports.contains(where: { $0.id == export.id }) { export.close() }
    }

    func reopen(_ export: MediaExportSession) {
        exports.removeAll { $0.id == export.id }
    }
}

struct SubtitleKindPicker: View {
    let title: String
    @Binding var selection: SRTOutputKind

    var body: some View {
        Picker(title, selection: $selection) {
            Text(L("原文")).tag(SRTOutputKind.source)
            Text(L("译文")).tag(SRTOutputKind.translation)
            Text(L("双语")).tag(SRTOutputKind.bilingual)
        }
    }
}

struct VideoExportProgress: View {
    let session: MediaExportSession

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: session.progress)
            HStack {
                Text(session.progress, format: .percent.precision(.fractionLength(0)))
                if let media = session.item.media, session.progress > 0, session.exportElapsed >= 2 {
                    if let fraction = session.passthrough ? session.progress : session.plan?.encodingFraction(at: session.progress) {
                        let speed = Double(media.durationMilliseconds) / 1000 * fraction / session.exportElapsed
                        let remaining = session.exportElapsed * (1 - fraction) / fraction
                        Text(L("预计剩余 \(TimecodeFormatter.formatDuration(seconds: remaining.rounded(.up)))"))
                        Text("\(speed, specifier: "%.2f")×")
                    } else {
                        Text(L("正在内封字幕…"))
                    }
                } else {
                    Text(L("正在导出视频…"))
                }
                Spacer()
                Button(L("取消")) { session.cancel() }.controlSize(.small)
            }
            .font(.caption.monospacedDigit())
        }
    }
}

#if os(macOS)
struct ExportedMovie: View {
    let url: URL

    var body: some View {
        HStack {
            Label(L("已导出：\(url.lastPathComponent)"), systemImage: "checkmark.circle.fill")
                .font(.callout).foregroundStyle(.green)
            Spacer()
            Button(L("在访达中显示")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }.controlSize(.small)
        }
    }
}
#else
struct MoviePreviewButton: View {
    let title: String
    let file: TemporaryExportFile
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: { Label(title, systemImage: "play.circle") }
            .sheet(isPresented: $showing) { IOSExportVideoPreview(file: file) }
    }
}
#endif

struct VideoExportDismissButton: View {
    let export: MediaExportSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button(export.isExporting ? L("收起") : L("关闭")) {
            if export.isExporting { VideoExportShelf.shared.minimize(export) }
            dismiss()
        }
        .keyboardShortcut(.cancelAction)
    }
}

struct VideoExportBar: ViewModifier {
    @State private var selected: MediaExportSession?
    private let shelf = VideoExportShelf.shared

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if !shelf.exports.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(shelf.exports) { session in
                            Button {
                                selected = session
                                shelf.reopen(session)
                            } label: {
                                HStack {
                                    Text(session.fileName).lineLimit(1).truncationMode(.middle).frame(maxWidth: 180)
                                    if session.isExporting {
                                        Text(session.progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                                    } else if session.errorMessage != nil {
                                        Label(L("失败"), systemImage: "exclamationmark.circle").foregroundStyle(.red)
                                    } else {
                                        Label(L("导出完成"), systemImage: "checkmark.circle").foregroundStyle(.green)
                                    }
                                }
                            }.buttonStyle(.bordered)
                        }
                    }
                    .padding(.horizontal).padding(.vertical, 6)
                }
                .background(.regularMaterial)
            }
        }
        .sheet(item: $selected) { export in
            MediaExportSheet(session: export)
        }
    }
}
