import SwiftUI

/// Retain the original session and its frozen subtitles while its sheet is hidden.
@Observable @MainActor
final class VideoExportShelf {
    static let shared = VideoExportShelf()
    private(set) var exports: [VideoExport] = []

    func minimize(_ export: VideoExport) {
        guard !exports.contains(where: { $0.id == export.id }) else { return }
        exports.append(export)
    }

    func dismiss(_ export: VideoExport) {
        if export.session.isExporting { minimize(export) }
        else if !exports.contains(where: { $0.id == export.id }) { export.session.close() }
    }

    func reopen(_ export: VideoExport) {
        exports.removeAll { $0.id == export.id }
    }
}

@MainActor
protocol VideoExportSession: AnyObject {
    var fileName: String { get }
    var isExporting: Bool { get }
    var progress: Double { get }
    var errorMessage: String? { get }
    func close()
}

enum VideoExport: Identifiable {
    case embedding(SubtitleEmbeddingSession)
    case burnIn(SubtitleBurnInSession)

    var session: any VideoExportSession {
        switch self {
        case .embedding(let session): session
        case .burnIn(let session): session
        }
    }

    var id: ObjectIdentifier { ObjectIdentifier(session) }
}

struct VideoExportDismissButton: View {
    let export: VideoExport
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button(export.session.isExporting ? L("收起") : L("关闭")) {
            if export.session.isExporting { VideoExportShelf.shared.minimize(export) }
            dismiss()
        }
        .keyboardShortcut(.cancelAction)
    }
}

struct VideoExportBar: ViewModifier {
    @State private var selected: VideoExport?
    private let shelf = VideoExportShelf.shared

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if !shelf.exports.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(shelf.exports) { export in
                            let session = export.session
                            Button {
                                selected = export
                                shelf.reopen(export)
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
            switch export {
            case .embedding(let session): SubtitleEmbeddingSheet(session: session)
            case .burnIn(let session): SubtitleBurnInSheet(session: session)
            }
        }
    }
}
