import CoreGraphics
import Foundation
import Observation
import VoxlineCore
import VoxlineMedia

/// The same frozen subtitle composition serves both native preview and export sheets.
@Observable @MainActor
final class SubtitleBurnInSession: VideoExportSession {
    enum Zoom: Int { case fit = 0, actual = 1, double = 2 }
    var zoom: Zoom = .fit {
        didSet {
            guard oldValue == .fit, zoom != .fit else { return }
            if let plan, let previewImage, previewImage.width >= Int(plan.renderSize.width) { return }
            originalImage = nil
            if previewImage != nil { refreshPreview() }
        }
    }
    private let parameters: TaskParameters?
    private var languageTag: String { options.kind.subtitleLanguageTag(parameters) }
    let previewOptions: BurnInPreviewOptions
    var options: BurnInOptions {
        didSet {
            guard options != oldValue else { return }
            sample = nil
            enhancementError = nil
            if options.kind != oldValue.kind || options.fontSize != oldValue.fontSize ||
               options.enhancement != oldValue.enhancement {
                if isPreparing { cancel() }
                discardPreview(keepOriginal: true)
            }
            exportedURL = nil
            temporaryExport = nil
            errorMessage = nil
        }
    }
    private(set) var plan: SubtitleBurnInPlan?
    var previewImage: CGImage?
    private(set) var originalImage: CGImage?
    private(set) var enhancementError: EnhancementError?
    private(set) var sampleProgress: Double?
    private(set) var sample: (file: TemporaryExportFile, estimatedSeconds: Double)?
    var position: Double = 0 {
        didSet {
            if oldValue != position { previewImage = nil; originalImage = nil; sample = nil }
        }
    }
    var previewCueID: UUID? {
        didSet { if previewCueID != oldValue { previewImage = nil } }
    }
    private var previewTime: Int64 {
        if options.enhancement != nil { return Int64(position * 1000) }
        return previewCueID.flatMap { previewOptions.cuesByID[$0]?.time } ?? 0
    }
    private(set) var isPreparing = false

    init(item: TaskMediaItem, mediaStore: LocalMediaStore = .shared, enhance: Bool = false, parameters: TaskParameters? = nil) {
        self.parameters = parameters
        previewOptions = BurnInPreviewOptions(cues: item.cues)
        var options = BurnInOptions()
        options.kind = item.cues.allSatisfy(\.hasTranslation) ? .bilingual : .source
        if enhance {
            options.enhancement = .init()
            if !item.cues.isEmpty { options.enhancement?.subtitles = .embedded }
        }
        self.options = options
        previewCueID = previewOptions.cues.first?.id
        super.init(item: item, mediaStore: mediaStore, suffix: enhance ? "enhanced" : "subtitled")
    }

    override func close() {
        super.close()
        discardPreview()
    }

    private func discardPreview(keepOriginal: Bool = false) {
        plan?.releaseAccess()
        plan = nil
        previewImage = nil
        if !keepOriginal { originalImage = nil }
        sample = nil
    }

    func refreshPreview(downloadModel: Bool = false) {
        guard !isPreparing, !isExporting else { return }
        enhancementError = nil
        isPreparing = true
        errorMessage = nil
        operation = Task { @MainActor in
            defer { isPreparing = false; operation = nil }
            do {
                if plan == nil {
                    let composed = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: mediaStore, downloadModel: downloadModel)
                    if Task.isCancelled { composed.releaseAccess(); return }
                    plan = composed
                }
                guard let plan else { throw EnhancementError.invalidGeometry }
                let limit = zoom == .fit ? CGSize(width: 1280, height: 720) : .zero
                let time = previewTime
                async let enhanced = plan.preview(atMilliseconds: time, maximumSize: limit)
                if options.enhancement != nil, originalImage == nil {
                    let original = try await plan.preview(atMilliseconds: time, maximumSize: limit, original: true)
                    try Task.checkCancellation()
                    originalImage = original
                }
                let image = try await enhanced
                try Task.checkCancellation()
                previewImage = image
            } catch {
                previewImage = nil
                recordPreviewError(error)
            }
        }
    }

    private func recordPreviewError(_ error: Error) {
        enhancementError = error as? EnhancementError
        errorMessage = error is CancellationError ? L("预览已取消。") : error.localizedDescription
    }

    func renderSample() {
        guard !isPreparing, !isExporting, sample == nil, let plan else { return }
        isPreparing = true
        sampleProgress = 0
        enhancementError = nil
        errorMessage = nil
        operation = Task {
            defer { isPreparing = false; sampleProgress = nil; operation = nil }
            do {
                let file = try TemporaryExportFile(fileName: "preview.mp4")
                let start = ContinuousClock.now
                try await SubtitleBurnInExporter.export(plan, to: file.url, codec: options.codec,
                    quality: .original, sampleStart: position, languageTag: languageTag) { self.sampleProgress = $0 }
                let elapsed = start.duration(to: .now).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                try Task.checkCancellation()
                sample = (file, seconds * plan.duration.seconds / min(5, plan.duration.seconds))
            } catch {
                recordPreviewError(error)
            }
        }
    }

    func startExport(to destination: URL, accessDirectory directory: URL, allowOverwrite: Bool,
                     temporaryFile: TemporaryExportFile? = nil) {
        guard !isPreparing else { return }
        export(to: destination, directory: directory, temporaryFile: temporaryFile,
               cancelledMessage: options.enhancement == nil ? L("烧录已取消，未发布输出文件。") : L("视频导出已取消。")) { [self] progress in
            defer { discardPreview() }
            if plan == nil { plan = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: mediaStore) }
            guard let plan else { throw EnhancementError.invalidGeometry }
            try await SubtitleBurnInExporter.export(plan, to: destination, codec: options.codec,
                quality: options.quality, allowOverwrite: allowOverwrite, languageTag: languageTag, progress: progress)
        }
    }
}
