@preconcurrency import AVFoundation
import CoreImage
import Foundation
import Synchronization
import VideoToolbox
import VoxlineCore

public struct VideoEnhancement: Sendable, Equatable {
    public enum Engine: Sendable { case coreImage, apple }
    public var engine: Engine = .coreImage
    public var appleImageMode = true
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
        if #available(macOS 26, iOS 26, *), VTSuperResolutionScalerConfiguration.isSupported {
            return VTSuperResolutionScalerConfiguration.supportedScaleFactors.filter { $0 > 1 }
        }
        #endif
        return []
    }

    public static var supportsRealtime: Bool {
        #if !targetEnvironment(simulator)
        if #available(macOS 26, iOS 26, *) { return VTLowLatencySuperResolutionScalerConfiguration.isSupported }
        #endif
        return false
    }

    public static var supportsInterpolation: Bool {
        #if !targetEnvironment(simulator)
        if #available(macOS 26, iOS 26, *) { return VTFrameRateConversionConfiguration.isSupported }
        #if os(macOS)
        // The 26 SDK declares isSupported for 15.4, but macOS 15 implements only processorSupported.
        if #available(macOS 15.4, *) { return VTFrameRateConversionConfiguration.processorSupported }
        #endif
        #endif
        return false
    }
}

public enum EnhancementError: LocalizedError, Equatable {
    case videoRequired, unsupportedColor, invalidGeometry
    case unsupported, interpolation, modelRequired, modelDownloadFailed, downloading, buffer
    case blackFrames, blackInput, blackScaler, blackComposite, blackEncoding, blackRemux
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
        case .blackFrames: String(localized: "超分成品抽检为黑屏，原片有画面。未确认合成器收到有效视频帧。", bundle: voxlineLocalizationBundle)
        case .blackInput: String(localized: "原画有画面，但写入 Apple 超分的输入缓冲区为黑屏。", bundle: voxlineLocalizationBundle)
        case .blackScaler: String(localized: "Apple 超分输入缓冲区有画面，输出缓冲区为黑屏。", bundle: voxlineLocalizationBundle)
        case .blackComposite: String(localized: "Apple 超分帧正常，写入视频合成缓冲区后变黑。", bundle: voxlineLocalizationBundle)
        case .blackEncoding: String(localized: "合成画面正常，编码后的视频抽检为黑屏。请尝试另一种编码。", bundle: voxlineLocalizationBundle)
        case .blackRemux: String(localized: "增强视频有画面，内封字幕后抽检为黑屏。", bundle: voxlineLocalizationBundle)
        case .buffer: String(localized: "无法创建或处理视频帧，请检查视频尺寸和可用内存。", bundle: voxlineLocalizationBundle)
        }
    }
}

extension CGImage {
    func peakGray() throws -> UInt8 {
        var pixels = [UInt8](repeating: 0, count: self.width * self.height)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let canvas = CGContext(data: bytes.baseAddress, width: self.width, height: self.height,
                bitsPerComponent: 8, bytesPerRow: self.width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { throw EnhancementError.buffer }
            canvas.draw(self, in: CGRect(x: 0, y: 0, width: self.width, height: self.height))
        }
        return pixels.max() ?? 0
    }
}

/// Only the serialized compositor mutates frame history. Preserve the failure across
/// AVFoundation's NSError wrapping so the sheet can report the stage that lost the picture.
final class SuperResolutionSequence: Sendable {
    private struct State {
        var independent = false
        var frames = 0
        var failure: EnhancementError?
        var visibleOutput = false
    }
    private let state = Mutex(State())
    private let imageMode: Bool
    init(imageMode: Bool = false) { self.imageMode = imageMode }
    var failure: EnhancementError? { state.withLock { $0.failure } }
    var visibleOutput: Bool { state.withLock { $0.visibleOutput } }

    func begin() { state.withLock { $0 = State() } }

    // Inspect the actual buffers crossing the VideoToolbox boundary. Rendering the
    // source CIImage alone cannot tell whether its conversion into a pool buffer worked.
    func upscale(_ input: CVPixelBuffer, source: CIImage, context: CIContext, hasReference: Bool,
                 render: (Bool) async throws -> CVPixelBuffer) async throws -> CIImage {
        let (independent, check) = state.withLock { state in
            defer { state.frames += 1 }
            return (imageMode || state.independent, state.frames < 4 || state.frames.isMultiple(of: 30))
        }
        let output = try await render(independent)
        guard check, try peak(output, context) <= 6 else { return CIImage(cvPixelBuffer: output) }
        let inputPeak = try peak(input, context)
        if inputPeak <= 6, try imagePeak(source, context) > 32 {
            state.withLock { $0.failure = .blackInput }
            throw EnhancementError.blackInput
        }
        guard inputPeak > 32 else { return CIImage(cvPixelBuffer: output) }
        // Only a temporal submission can benefit from dropping its references.
        if hasReference && !independent {
            let retry = try await render(true)
            if try peak(retry, context) > 6 {
                state.withLock { $0.independent = true }
                return CIImage(cvPixelBuffer: retry)
            }
        }
        state.withLock { $0.failure = .blackScaler }
        throw EnhancementError.blackScaler
    }

    func checkComposite(_ output: CVPixelBuffer, image: CIImage, context: CIContext) throws {
        let frames = state.withLock { $0.frames }
        guard frames <= 4 || frames % 30 == 1 else { return }
        if try peak(output, context) > 6 {
            state.withLock { $0.visibleOutput = true }
        } else if try imagePeak(image, context) > 32 {
            state.withLock { $0.failure = .blackComposite }
            throw EnhancementError.blackComposite
        }
    }

    private func peak(_ buffer: CVPixelBuffer, _ context: CIContext) throws -> UInt8 {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let bgra = format == kCVPixelFormatType_32BGRA
        let limited = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        guard bgra || limited || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else {
            return try imagePeak(CIImage(cvPixelBuffer: buffer), context)
        }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw EnhancementError.buffer }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let strideBytes = bgra ? CVPixelBufferGetBytesPerRow(buffer) : CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard let base = bgra ? CVPixelBufferGetBaseAddress(buffer) : CVPixelBufferGetBaseAddressOfPlane(buffer, 0)
        else { throw EnhancementError.buffer }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        var maximum: UInt8 = 0
        for y in stride(from: 0, to: height, by: max(1, height / 36)) {
            let row = base.advanced(by: y * strideBytes).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: 0, to: width, by: max(1, width / 64)) {
                let value = bgra ? max(row[x*4], row[x*4+1], row[x*4+2]) : row[x]
                maximum = max(maximum, value)
            }
        }
        return limited ? max(16, maximum) - 16 : maximum
    }

    private func imagePeak(_ image: CIImage, _ context: CIContext) throws -> UInt8 {
        let small = image.transformed(by: CGAffineTransform(scaleX: 64 / image.extent.width, y: 36 / image.extent.height))
        guard let sample = context.createCGImage(small, from: CGRect(x: 0, y: 0, width: 64, height: 36))
        else { throw EnhancementError.buffer }
        return try sample.peakGray()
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
    private let pending = Mutex<Task<Void, Never>?>(nil)
    private let filters: [any NativeFrameFilter]
    private var lastBatch: CompositionBatch?
    let sequence: SuperResolutionSequence?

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
        self.overlay = overlay
        if case .export = mode, options.engine == .apple { sequence = SuperResolutionSequence(imageMode: options.appleImageMode) }
        else { sequence = nil }
        context = CIContext(options: [.cacheIntermediates: false])
        self.options = options
        self.step = step
        self.nextID = nextID
        sourceRange = range
        timeRange = CMTimeRange(start: .zero, duration: duration)
        self.sourceID = sourceID
        requiredSourceTrackIDs = [sourceID, nextID].compactMap { $0.map { NSNumber(value: $0) } }
        filters = try await nativeFilters(size: size, options: options, mode: mode, sequence: sequence)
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
                    // A still, a trial and a full export each start a new temporal sequence.
                    if let sequence, lastBatch !== batch {
                        sequence.begin()
                        if lastBatch != nil {
                            for filter in filters { try filter.restartSequence() }
                        }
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
        if let sequence {
            try context.renderVideoFrame(rendered, to: output)
            try sequence.checkComposite(output, image: rendered, context: context)
        } else {
            context.render(rendered, to: output)
        }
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
        let index = CMTimeGetSeconds(time - sourceRange.start) / step.seconds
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
