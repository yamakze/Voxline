import SwiftUI
import UniformTypeIdentifiers
import VoxlineCore
import VoxlineMedia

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

@Observable @MainActor
class VideoExportSession {
    let item: TaskMediaItem
    let mediaStore: LocalMediaStore
    var fileName: String
    var errorMessage: String?
    var exportedURL: URL?
    var temporaryExport: TemporaryExportFile?
    private(set) var isChoosingDestination = false
    private(set) var isExporting = false
    private(set) var progress: Double = 0
    @ObservationIgnored var operation: Task<Void, Never>?

    init(item: TaskMediaItem, mediaStore: LocalMediaStore, suffix: String) {
        self.item = item
        self.mediaStore = mediaStore
        let base = ((item.media?.fileName ?? item.title) as NSString).deletingPathExtension
        fileName = "\(base).\(suffix).mp4"
    }

    func cancel() { operation?.cancel() }
    func close() { cancel(); temporaryExport = nil }

    func chooseDestination(_ start: @escaping (URL, URL, Bool, TemporaryExportFile?) -> Void) {
        guard !isExporting, !isChoosingDestination else { return }
        #if os(macOS)
        isChoosingDestination = true
        Task {
            defer { isChoosingDestination = false }
            guard let url = await MacExportDestinationPicker.choose(suggestedName: fileName, contentType: .mpeg4Movie) else { return }
            start(url, url, true, nil)
        }
        #else
        do {
            let file = try TemporaryExportFile(fileName: fileName)
            start(file.url, file.directory, true, file)
        } catch { errorMessage = error.localizedDescription }
        #endif
    }

    func export(to destination: URL, directory: URL, temporaryFile: TemporaryExportFile?, cancelledMessage: String,
                write: @escaping @MainActor (@escaping @MainActor @Sendable (Double) -> Void) async throws -> Void) {
        guard !isExporting else { return }
        errorMessage = nil
        exportedURL = nil
        temporaryExport = nil
        isExporting = true
        progress = 0
        operation = Task {
            #if os(iOS)
            let activityID = IOSActivityGuard.shared.begin { [weak self] in self?.cancel() }
            #endif
            let access = directory.startAccessingSecurityScopedResource()
            defer {
                #if os(iOS)
                IOSActivityGuard.shared.end(activityID)
                #endif
                if access { directory.stopAccessingSecurityScopedResource() }
                isExporting = false
                operation = nil
            }
            do {
                try await write { self.progress = $0 }
                try Task.checkCancellation()
                temporaryExport = temporaryFile
                exportedURL = destination
            } catch {
                errorMessage = error is CancellationError ? cancelledMessage : error.localizedDescription
            }
        }
    }
}

enum VideoExport: Identifiable {
    case embedding(SubtitleEmbeddingSession)
    case burnIn(SubtitleBurnInSession)

    var session: VideoExportSession {
        switch self {
        case .embedding(let session): session
        case .burnIn(let session): session
        }
    }

    var id: ObjectIdentifier { ObjectIdentifier(session) }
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
    let session: VideoExportSession
    let label: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: session.progress)
            HStack {
                Text(label).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button(L("取消")) { session.cancel() }.controlSize(.small)
            }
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
