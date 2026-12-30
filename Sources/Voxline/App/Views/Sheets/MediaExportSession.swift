import CoreGraphics
import Foundation
import UniformTypeIdentifiers
import Observation
import VoxlineCore
import VoxlineMedia

/// One frozen media snapshot and subtitle selection serve SRT, passthrough and rendered video.
@Observable @MainActor
final class MediaExportSession: Identifiable {
    let item: TaskMediaItem
    private let mediaStore: LocalMediaStore
    private var customFileName: String?
    var fileName: String {
        get {
            if let customFileName { return customFileName }
            let base = ((item.media?.fileName ?? item.title) as NSString).deletingPathExtension
            let suffix = enhancing ? "enhanced" : passthrough ? "embedded" : "subtitled"
            return "\(base).\(suffix).mp4"
        }
        set {
            customFileName = newValue
            temporaryExport = nil
            exportedURL = nil
            errorMessage = nil
        }
    }
    var errorMessage: String?
    var exportedURL: URL?
    var temporaryExport: TemporaryExportFile?
    private(set) var isChoosingDestination = false
    private(set) var isExporting = false
    private(set) var progress: Double = 0
    private(set) var exportElapsed: Double = 0
    @ObservationIgnored private var operation: Task<Void, Never>?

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
    let previewOptions: BurnInPreviewOptions
    @ObservationIgnored private lazy var timeline = SubtitleTimeline(cues: item.cues)
    let missingTranslationCount: Int
    var languageTag: String { kind.subtitleLanguageTag(parameters) }
    var incomplete: Bool { kind != .source && missingTranslationCount > 0 }
    var busy: Bool { isPreparing || isExporting || isChoosingDestination }
    var passthrough: Bool { !enhancing && video.subtitles == .embedded }
    var kind: SRTOutputKind { didSet { if kind != oldValue { invalidateOutput() } } }
    var fontSize = 36.0 { didSet { if fontSize != oldValue { invalidateOutput() } } }
    var codec: BurnInCodec = .h264 { didSet { invalidateOutput(keepPreview: true) } }
    var quality: BurnInQuality = .original { didSet { invalidateOutput(keepPreview: true) } }
    var video: BurnInOptions.EnhancedVideo {
        didSet {
            guard video != oldValue else { return }
            invalidateOutput()
        }
    }
    var enhancing: Bool {
        didSet {
            if !enhancing && video.subtitles == .none { video.subtitles = .embedded }
            invalidateOutput()
        }
    }

    private var options: BurnInOptions {
        var options = BurnInOptions()
        options.kind = kind
        options.fontSize = fontSize
        options.enhancement = enhancing ? video : nil
        return options
    }

    private func invalidateOutput(keepPreview: Bool = false) {
        if !keepPreview {
            if isPreparing { cancel() }
            discardPreview(keepOriginal: enhancing)
        }
        sample = nil
        enhancementError = nil
        exportedURL = nil
        temporaryExport = nil
        errorMessage = nil
    }

    private(set) var plan: SubtitleBurnInPlan?
    var previewImage: CGImage?
    private(set) var originalImage: CGImage?
    private(set) var enhancementError: EnhancementError?
    private(set) var sampleProgress: Double?
    private(set) var sample: (file: TemporaryExportFile, estimatedSeconds: Double)?
    var position: Double = 0 {
        didSet {
            guard oldValue != position else { return }
            if previewImage != nil { previewImage = nil }
            if originalImage != nil { originalImage = nil }
            if sample != nil { sample = nil }
            updatePreviewSelection()
        }
    }
    var previewTime: Int64 { Int64((position * 1000).rounded()) }
    private(set) var previewCues: [SubtitleCue] = []
    private var activePreviewCueID: UUID?
    var previewCueID: UUID? {
        get { activePreviewCueID }
        set {
            if let newValue, let cue = previewOptions.cuesByID[newValue] {
                position = Double(cue.time) / 1000
            }
        }
    }
    @ObservationIgnored private var previewCueIndices: [Int] = []
    private(set) var isPreparing = false

    private func updatePreviewSelection() {
        let indices = timeline.interval(atMilliseconds: previewTime)?.cueIndices ?? []
        guard indices != previewCueIndices else { return }
        previewCueIndices = indices
        let cues = indices.map { item.cues[$0] }
        previewCues = cues
        let cueID = cues.first(where: { previewOptions.cuesByID[$0.id] != nil })?.id
        if cueID != activePreviewCueID { activePreviewCueID = cueID }
    }

    init(item: TaskMediaItem, mediaStore: LocalMediaStore = .shared, parameters: TaskParameters? = nil) {
        self.item = item
        self.mediaStore = mediaStore
        self.parameters = parameters
        previewOptions = BurnInPreviewOptions(cues: item.cues)
        position = Double(item.cues.first?.startMilliseconds ?? 0) / 1000
        let missing = item.cues.count { !$0.hasTranslation }
        missingTranslationCount = missing
        kind = missing == 0 ? .bilingual : .source
        var video = BurnInOptions.EnhancedVideo()
        if !item.cues.isEmpty { video.subtitles = .embedded }
        self.video = video
        enhancing = item.cues.isEmpty && item.kind == .video
        updatePreviewSelection()
    }

    func cancel() { operation?.cancel() }

    func close() {
        cancel()
        temporaryExport = nil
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
        guard !busy, !passthrough else { return }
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
                if enhancing, originalImage == nil {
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
                try await SubtitleBurnInExporter.export(plan, to: file.url, codec: codec,
                    quality: .original, sampleStart: position, languageTag: languageTag) { self.sampleProgress = $0 }
                let seconds = start.duration(to: .now) / .seconds(1)
                try Task.checkCancellation()
                sample = (file, seconds * plan.duration.seconds / min(5, plan.duration.seconds))
            } catch {
                recordPreviewError(error)
            }
        }
    }

    func startExport(to destination: URL, accessDirectory directory: URL, allowOverwrite: Bool,
                     temporaryFile: TemporaryExportFile? = nil) {
        guard !isPreparing, !isExporting else { return }
        if passthrough {
            export(to: destination, directory: directory, temporaryFile: temporaryFile,
                   cancelledMessage: L("导出已取消。")) { [item, kind, languageTag, mediaStore] progress in
                try await SubtitleEmbeddingExporter.export(item: item, kind: kind, to: destination,
                    languageTag: languageTag, allowOverwrite: allowOverwrite, mediaStore: mediaStore, progress: progress)
            }
            return
        }
        export(to: destination, directory: directory, temporaryFile: temporaryFile,
               cancelledMessage: enhancing ? L("视频导出已取消。") : L("烧录已取消，未发布输出文件。")) { [self] progress in
            defer { discardPreview() }
            if plan == nil { plan = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: mediaStore) }
            guard let plan else { throw EnhancementError.invalidGeometry }
            try await SubtitleBurnInExporter.export(plan, to: destination, codec: codec,
                quality: enhancing ? .original : quality, allowOverwrite: allowOverwrite, languageTag: languageTag, progress: progress)
        }
    }

    func chooseDestination() {
        guard !isExporting, !isChoosingDestination else { return }
        #if os(macOS)
        isChoosingDestination = true
        Task {
            defer { isChoosingDestination = false }
            guard let url = await MacExportDestinationPicker.choose(suggestedName: fileName, contentType: .mpeg4Movie) else { return }
            startExport(to: url, accessDirectory: url, allowOverwrite: true)
        }
        #else
        do {
            let file = try TemporaryExportFile(fileName: fileName)
            startExport(to: file.url, accessDirectory: file.directory, allowOverwrite: true, temporaryFile: file)
        } catch { errorMessage = error.localizedDescription }
        #endif
    }

    private func export(to destination: URL, directory: URL, temporaryFile: TemporaryExportFile?, cancelledMessage: String,
                write: @escaping @MainActor (@escaping @MainActor @Sendable (Double) -> Void) async throws -> Void) {
        guard !isExporting else { return }
        errorMessage = nil
        exportedURL = nil
        temporaryExport = nil
        isExporting = true
        progress = 0
        exportElapsed = 0
        operation = Task { [self] in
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
                let start = ContinuousClock.now
                try await write { fraction in
                    self.progress = fraction
                    self.exportElapsed = start.duration(to: .now) / .seconds(1)
                }
                try Task.checkCancellation()
                temporaryExport = temporaryFile
                exportedURL = destination
            } catch {
                errorMessage = error is CancellationError ? cancelledMessage : error.localizedDescription
            }
        }
    }
}

extension SRTOutputKind {
    func subtitleLanguageTag(_ parameters: TaskParameters?) -> String {
        let code = self == .source ? parameters?.transcription.languageCode : parameters?.translation?.targetLanguage
        return code.flatMap { $0.isEmpty ? nil : $0 } ?? "und"
    }
}
