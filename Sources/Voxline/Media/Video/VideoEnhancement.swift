@preconcurrency import AVFoundation
import CoreImage
import Foundation
import Synchronization
import VideoToolbox
import VoxlineCore

public struct VideoEnhancement: Sendable, Equatable {
    public enum Engine: Sendable { case coreImage, apple }
    public var engine: Engine = .coreImage
    public var appleImageMode = false
    public var scale = 2
    public var noiseReduction = 0.005
    public var sharpness = 1.0
    public var contrast = 1.03
    public var saturation = 1.0
    public var interpolate = false
    public init() {}

    static func requireSDR(_ video: AVAssetTrack) async throws {
        let formats = try await video.load(.formatDescriptions)
        guard !(try await video.load(.mediaCharacteristics)).contains(.containsHDRVideo) else { throw EnhancementError.unsupportedColor }
        for format in formats {
            guard let values = CMFormatDescriptionGetExtensions(format) else { continue }
            let extensions = values as NSDictionary
            let transfer = extensions[kCMFormatDescriptionExtension_TransferFunction] as? String
            let primaries = extensions[kCMFormatDescriptionExtension_ColorPrimaries] as? String
            if transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
                || transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
                || primaries == kCVImageBufferColorPrimaries_ITU_R_2020 as String
                || primaries == kCVImageBufferColorPrimaries_P3_D65 as String {
                throw EnhancementError.unsupportedColor
            }
        }
    }

    public static var appleScales: [Int] {
        #if !targetEnvironment(simulator)
        if #available(iOS 26, *), VTSuperResolutionScalerConfiguration.isSupported {
            return VTSuperResolutionScalerConfiguration.supportedScaleFactors.filter { $0 > 1 }
        }
        #endif
        return []
    }

    public static var supportsRealtime: Bool {
        #if !targetEnvironment(simulator)
        if #available(iOS 26, *) { return VTLowLatencySuperResolutionScalerConfiguration.isSupported }
        #endif
        return false
    }

    public static var supportsInterpolation: Bool {
        #if !targetEnvironment(simulator)
        if #available(iOS 26, *) { return VTFrameRateConversionConfiguration.isSupported }
        #endif
        return false
    }
}

public enum EnhancementError: LocalizedError, Equatable {
    case videoRequired, unsupportedColor, invalidGeometry
    case unsupported, interpolation, modelRequired, modelDownloadFailed, downloading, buffer
    public var errorDescription: String? {
        switch self {
        case .videoRequired: String(localized: "请选取包含视频轨的媒体。", bundle: voxlineLocalizationBundle)
        case .unsupportedColor: String(localized: "仅支持 SDR 视频，无法处理 HDR 或广色域输入。", bundle: voxlineLocalizationBundle)
        case .invalidGeometry: String(localized: "无法确定视频的尺寸、方向或帧时间。", bundle: voxlineLocalizationBundle)
        case .unsupported: String(localized: "此系统、设备或视频尺寸不支持所选超分倍率。", bundle: voxlineLocalizationBundle)
        case .interpolation: String(localized: "此设备、视频尺寸或源帧率不支持补帧至 60 fps。", bundle: voxlineLocalizationBundle)
        case .modelRequired: String(localized: "需要先下载 Apple 超分模型。", bundle: voxlineLocalizationBundle)
        case .downloading: String(localized: "系统正在下载超分模型，完成后请重新预览。", bundle: voxlineLocalizationBundle)
        case .modelDownloadFailed: String(localized: "Apple 超分模型下载失败（-19743）。请检查网络后重试。", bundle: voxlineLocalizationBundle)
        case .buffer: String(localized: "无法创建或处理视频帧，请检查视频尺寸和可用内存。", bundle: voxlineLocalizationBundle)
        }
    }
}

// One instruction owns its filter state. Serialize requests across preview, seeking and export.
final class EnhancementInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let requiredSourceTrackIDs: [NSValue]?
    let sourceID: CMPersistentTrackID
    let nextID: CMPersistentTrackID?
    let sourceRange: CMTimeRange
    let step: CMTime
    let size: CGSize
    private let naturalSize: CGSize
    private let transform: CGAffineTransform
    let options: VideoEnhancement
    enum Mode { case playback, export(downloadModel: Bool) }
    let overlay: (@Sendable (CIImage, Double) throws -> CIImage)?
    let context: CIContext
    // AVAssetExportSession can report input completion while super-resolution is still rendering.
    let renderedTime: Mutex<CMTime>?
    private let pending = Mutex<Task<Void, Never>?>(nil)
    private let filters: [any NativeFrameFilter]
    private var lastBatch: CompositionBatch?

    @MainActor init(track: AVAssetTrack, sourceID: CMPersistentTrackID, duration: CMTime, range: CMTimeRange, step: CMTime, nextID: CMPersistentTrackID?,
         options: VideoEnhancement, mode: Mode, overlay: (@Sendable (CIImage, Double) throws -> CIImage)? = nil) async throws {
        let raw = try await track.load(.naturalSize)
        let preferred = try await track.load(.preferredTransform)
        let bounds = CGRect(origin: .zero, size: raw).applying(preferred)
        naturalSize = raw
        // A non-square pixel aspect ratio can give a fractional display width (e.g. 853⅓).
        // Choose one even square-pixel raster before configuring either the scaler or the encoder.
        size = CGSize(width: (bounds.width / 2).rounded() * 2, height: (bounds.height / 2).rounded() * 2)
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite,
              raw.width > 0, raw.height > 0, step.seconds > 0, step.seconds.isFinite, options.scale > 0 else { throw EnhancementError.invalidGeometry }
        // Convert the track's top-left coordinate transform to Core Image's bottom-left coordinates.
        transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: raw.height)
            .concatenating(preferred)
            .concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -bounds.minX, ty: bounds.maxY))
            .concatenating(CGAffineTransform(scaleX: size.width / bounds.width, y: size.height / bounds.height))
        if case .export = mode { renderedTime = Mutex(.invalid) } else { renderedTime = nil }
        self.overlay = overlay
        context = CIContext(options: [.cacheIntermediates: false])
        self.options = options
        self.step = step
        self.nextID = nextID
        sourceRange = range
        timeRange = CMTimeRange(start: .zero, duration: duration)
        self.sourceID = sourceID
        requiredSourceTrackIDs = [sourceID, nextID].compactMap { $0.map { NSNumber(value: $0) } }
        filters = try await nativeFilters(size: size, options: options, mode: mode)
    }

    func composition() -> AVVideoComposition {
        let result = AVMutableVideoComposition()
        result.customVideoCompositorClass = EnhancementCompositor.self
        result.instructions = [self]
        if !options.interpolate { result.sourceTrackIDForFrameTiming = sourceID }
        result.renderSize = CGSize(width: size.width * CGFloat(options.scale), height: size.height * CGFloat(options.scale))
        result.frameDuration = options.interpolate ? CMTime(value: 1, timescale: 60) : step
        return result
    }

    fileprivate func enqueue(_ request: AVAsynchronousVideoCompositionRequest, batch: CompositionBatch) {
        pending.withLock { tail in
            let previous = tail
            tail = Task.detached { [self] in
                defer { batch.pending.leave() }
                await previous?.value
                if batch.cancelled.withLock({ $0 }) {
                    request.finishCancelledRequest()
                    return
                }
                do {
                    if lastBatch !== batch {
                        for filter in filters { filter.resetReferences() }
                        lastBatch = batch
                    }
                    try await render(request)
                }
                catch { request.finish(with: error) }
            }
        }
    }

    private func render(_ request: AVAsynchronousVideoCompositionRequest) async throws {
        guard let output = request.renderContext.newPixelBuffer() else { throw EnhancementError.buffer }
        let time = request.compositionTime
        let image: CIImage
        if let source = request.sourceFrame(byTrackID: sourceID) {
            image = try await enhance(source, request: request)
        } else {
            // Empty edits and audio-only tails have no corresponding source video sample.
            guard request.sourceTrackIDs.isEmpty else { throw EnhancementError.buffer }
            image = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: request.renderContext.size))
        }
        let rendered = try overlay?(image, time.seconds) ?? image
        context.render(rendered, to: output)
        renderedTime?.withLock { $0 = time }
        request.finish(withComposedVideoFrame: output)
    }

    private func enhance(_ source: CVPixelBuffer, request: AVAsynchronousVideoCompositionRequest) async throws -> CIImage {
        let time = request.compositionTime
        let rect = CGRect(origin: .zero, size: size)
        func orientedFrame(_ buffer: CVPixelBuffer) throws -> CIImage {
            let aperture = CVImageBufferGetCleanRect(buffer)
            guard !aperture.isEmpty else { throw EnhancementError.invalidGeometry }
            let display = CGAffineTransform(translationX: -aperture.minX, y: -aperture.minY)
                .concatenating(CGAffineTransform(scaleX: naturalSize.width / aperture.width,
                                                y: naturalSize.height / aperture.height))
                .concatenating(transform)
            return CIImage(cvPixelBuffer: buffer).cropped(to: aperture)
                .clampedToExtent().transformed(by: display).cropped(to: rect)
        }
        var image = try orientedFrame(source)
        if !filters.isEmpty {
            let index = (time - sourceRange.start).seconds / step.seconds
            let start = sourceRange.start + CMTimeMultiply(step, multiplier: Int32(floor(index)))
            let phase = Float(index - floor(index))
            var next: CIImage?
            if let nextID, phase > 0.0001, phase < 0.9999, time + step < sourceRange.end,
               let buffer = request.sourceFrame(byTrackID: nextID) {
                next = try orientedFrame(buffer)
            }
            for filter in filters {
                image = try await filter.process(image, next: next, phase: phase, start: start, time: time, step: step, context: context)
            }
        }
        if options.engine == .coreImage {
            if options.noiseReduction > 0 {
                image = image.clampedToExtent().applyingFilter("CINoiseReduction",
                    parameters: ["inputNoiseLevel": options.noiseReduction, "inputSharpness": 0.0]).cropped(to: rect)
            }
            if options.scale > 1 {
                image = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: options.scale, kCIInputAspectRatioKey: 1])
            }
            if options.sharpness > 0 {
                image = image.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: options.sharpness])
            }
            if options.contrast != 1 || options.saturation != 1 {
                image = image.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: options.contrast, kCIInputSaturationKey: options.saturation])
            }
        }
        return image
    }
}

// Cancellation belongs to the requesting compositor, even when a preview and export share an instruction.
private final class CompositionBatch: Sendable {
    let pending = DispatchGroup()
    let cancelled = Mutex(false)
}

private final class EnhancementCompositor: NSObject, AVVideoCompositing {
    private let requests = Mutex(CompositionBatch())

    func cancelAllPendingVideoCompositionRequests() {
        let old = requests.withLock { current in
            defer { current = CompositionBatch() }
            return current
        }
        old.cancelled.withLock { $0 = true }
        old.pending.wait()
    }

    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_32BGRA]]
    }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    }
    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}
    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = request.videoCompositionInstruction as? EnhancementInstruction else {
            request.finish(with: EnhancementError.invalidGeometry)
            return
        }
        let batch = requests.withLock { current in
            current.pending.enter()
            return current
        }
        instruction.enqueue(request, batch: batch)
    }
}
