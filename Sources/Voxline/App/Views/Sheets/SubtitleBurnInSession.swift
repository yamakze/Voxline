import CoreGraphics
import Foundation
import Observation
import VoxlineCore
import VoxlineMedia

/// The same frozen subtitle composition serves both native preview and export sheets.
@Observable @MainActor
final class SubtitleBurnInSession: VideoExportSession {
    let previewOptions: BurnInPreviewOptions
    var options: BurnInOptions {
        didSet {
            guard options != oldValue else { return }
            if options.kind != oldValue.kind || options.fontSize != oldValue.fontSize {
                discardPreview()
            }
            exportedURL = nil
            temporaryExport = nil
            errorMessage = nil
        }
    }
    private(set) var plan: SubtitleBurnInPlan?
    var previewImage: CGImage?
    var previewCueID: UUID? {
        didSet { if previewCueID != oldValue { previewImage = nil } }
    }
    private var previewTime: Int64 {
        previewCueID.flatMap { previewOptions.cuesByID[$0]?.time } ?? 0
    }
    private(set) var isPreparing = false

    init(item: TaskMediaItem, mediaStore: LocalMediaStore = .shared) {
        previewOptions = BurnInPreviewOptions(cues: item.cues)
        var options = BurnInOptions()
        options.kind = item.cues.allSatisfy(\.hasTranslation) ? .bilingual : .source
        self.options = options
        previewCueID = previewOptions.cues.first?.id
        super.init(item: item, mediaStore: mediaStore, suffix: "subtitled")
    }

    override func close() {
        super.close()
        discardPreview()
    }

    private func discardPreview() {
        plan?.releaseAccess()
        plan = nil
        previewImage = nil
    }

    func refreshPreview() {
        operation?.cancel()
        isPreparing = true
        errorMessage = nil
        exportedURL = nil
        temporaryExport = nil
        operation = Task { @MainActor in
            defer { isPreparing = false; operation = nil }
            do {
                if plan == nil {
                    let composed = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: mediaStore)
                    if Task.isCancelled { composed.releaseAccess(); return }
                    plan = composed
                }
                guard let plan else { throw BurnInError.invalidGeometry }
                let image = try await plan.preview(atMilliseconds: previewTime, maximumSize: CGSize(width: 1280, height: 720))
                try Task.checkCancellation()
                previewImage = image
            } catch {
                previewImage = nil
                errorMessage = error is CancellationError ? String(localized: "预览已取消。", bundle: appLocalizationBundle) : error.localizedDescription
            }
        }
    }

    func startExport(to destination: URL, accessDirectory directory: URL, allowOverwrite: Bool,
                     temporaryFile: TemporaryExportFile? = nil) {
        guard !isPreparing else { return }
        export(to: destination, directory: directory, temporaryFile: temporaryFile,
               cancelledMessage: String(localized: "烧录已取消，未发布输出文件。", bundle: appLocalizationBundle)) { [self] progress in
            defer { plan?.releaseAccess(); plan = nil }
            if plan == nil { plan = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: mediaStore) }
            guard let plan else { throw BurnInError.invalidGeometry }
            try await SubtitleBurnInExporter.export(plan, to: destination, codec: options.codec,
                quality: options.quality, allowOverwrite: allowOverwrite, progress: progress)
        }
    }
}
