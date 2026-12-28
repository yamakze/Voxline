import CoreImage
import Foundation
@preconcurrency import VideoToolbox

extension CIContext {
    // Complete the GPU write before handing a pooled surface to a different processor or encoder.
    func renderVideoFrame(_ image: CIImage, to buffer: CVPixelBuffer) throws {
        let destination = CIRenderDestination(pixelBuffer: buffer)
        let task = try startTask(toRender: image, to: destination)
        _ = try task.waitUntilCompleted()
    }
}

protocol NativeFrameFilter: Sendable {
    func restartSequence() throws
    func process(_ image: CIImage, next: CIImage?, phase: Float, start: CMTime, time: CMTime, step: CMTime, context: CIContext) async throws -> CIImage
}

// Model loading and session startup must stay off the main actor.
@concurrent
func nativeFilters(size: CGSize, options: VideoEnhancement, mode: EnhancementInstruction.Mode, sequence: SuperResolutionSequence?) async throws -> [any NativeFrameFilter] {
    var filters: [any NativeFrameFilter] = []
    #if !targetEnvironment(simulator)
    let w = Int(size.width), h = Int(size.height)
    if options.interpolate {
        guard #available(macOS 15.4, iOS 26, *), VideoEnhancement.supportsInterpolation,
              let config = VTFrameRateConversionConfiguration(frameWidth: w, frameHeight: h, usePrecomputedFlow: false,
                  qualityPrioritization: .normal, revision: VTFrameRateConversionConfiguration.defaultRevision)
        else { throw EnhancementError.interpolation }
        filters.append(try AppleFrameFilter(config, width: w, height: h, scale: 1))
    }
    if options.engine == .apple {
        // Fail explicitly when Apple super-resolution is unavailable instead of silently falling back to Core Image.
        guard #available(macOS 26, iOS 26, *) else { throw EnhancementError.unsupported }
        switch mode {
        case .playback:
            guard VTLowLatencySuperResolutionScalerConfiguration.isSupported,
                  VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: w, frameHeight: h).contains(Float(options.scale))
            else { throw EnhancementError.unsupported }
            let config = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: w, frameHeight: h, scaleFactor: Float(options.scale))
            filters.append(try AppleFrameFilter(config, width: w, height: h, scale: options.scale))
        case .export(let downloadModel):
            func configuration() throws -> VTSuperResolutionScalerConfiguration {
                guard VideoEnhancement.appleScales.contains(options.scale),
                      let config = VTSuperResolutionScalerConfiguration(frameWidth: w, frameHeight: h, scaleFactor: options.scale,
                          inputType: options.appleImageMode ? .image : .video, usePrecomputedFlow: false, qualityPrioritization: .normal,
                          revision: VTSuperResolutionScalerConfiguration.defaultRevision) else { throw EnhancementError.unsupported }
                return config
            }
            var config = try configuration()
            if config.configurationModelStatus == .downloadRequired {
                guard downloadModel else { throw EnhancementError.modelRequired }
                // Cancellation stops waiting. VideoToolbox owns the underlying download.
                let download = AsyncStream<NSError?> { continuation in
                    config.downloadConfigurationModel { error in
                        continuation.yield(error as NSError?)
                        continuation.finish()
                    }
                }
                for await error in download {
                    try Task.checkCancellation()
                    // A new configuration may already see the installed asset despite a failed callback.
                    config = try configuration()
                    if let error, config.configurationModelStatus != .ready {
                        guard error.domain == VTFrameProcessorErrorDomain, error.code == -19743 else { throw error }
                        if config.configurationModelStatus == .downloadRequired { throw EnhancementError.modelDownloadFailed }
                    }
                }
                if Task.isCancelled { throw EnhancementError.downloading }
            }
            guard config.configurationModelStatus == .ready else { throw EnhancementError.downloading }
            filters.append(try AppleFrameFilter(config, width: w, height: h, scale: options.scale, interpolated: options.interpolate, sequence: sequence))
        }
    }
    #else
    if options.engine == .apple { throw EnhancementError.unsupported }
    if options.interpolate { throw EnhancementError.interpolation }
    #endif
    return filters
}

#if !targetEnvironment(simulator)
@available(macOS 15.4, iOS 26, *)
private final class AppleFrameFilter: NativeFrameFilter, @unchecked Sendable {
    private var processor = VTFrameProcessor()
    private let config: any VTFrameProcessorConfiguration
    private let interpolated: Bool
    private let sequence: SuperResolutionSequence?
    private let sourcePool: CVPixelBufferPool
    private let outputPool: CVPixelBufferPool
    // Access is serialized by the composition instruction, including jumps between preview and export.
    private var references: (first: VTFrameProcessorFrame, second: VTFrameProcessorFrame, time: CMTime)?
    private var previous: (input: VTFrameProcessorFrame, output: VTFrameProcessorFrame)?

    init(_ config: any VTFrameProcessorConfiguration, width: Int, height: Int, scale: Int, interpolated: Bool = false, sequence: SuperResolutionSequence? = nil) throws {
        self.sequence = sequence
        self.interpolated = interpolated
        self.config = config
        func pool(_ attributes: [String: any Sendable], scale: Int) throws -> CVPixelBufferPool {
            let key = kCVPixelBufferPixelFormatTypeKey as String
            let formats = attributes[key] as? [OSType] ?? [attributes[key] as? OSType].compactMap { $0 }
            let preferred = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_32BGRA]
            guard let type = preferred.first(where: formats.contains) ?? formats.first else { throw EnhancementError.buffer }
            let target: [String: any Sendable] = [
                key: type,
                kCVPixelBufferWidthKey as String: width * scale,
                kCVPixelBufferHeightKey as String: height * scale,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int]()
            ]
            var resolved: CFDictionary?
            guard CVPixelBufferCreateResolvedAttributesDictionary(nil, [attributes, target] as CFArray, &resolved) == kCVReturnSuccess,
                  let resolved else { throw EnhancementError.buffer }
            var pool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, resolved, &pool) == kCVReturnSuccess,
                  let pool else { throw EnhancementError.buffer }
            return pool
        }
        sourcePool = try pool(config.sourcePixelBufferAttributes, scale: 1)
        outputPool = try pool(config.destinationPixelBufferAttributes, scale: scale)
        try processor.startSession(configuration: config)
    }

    deinit { processor.endSession() }

    func restartSequence() throws {
        references = nil
        previous = nil
        processor.endSession()
        processor = VTFrameProcessor()
        try processor.startSession(configuration: config)
    }

    func process(_ image: CIImage, next: CIImage?, phase: Float, start: CMTime, time: CMTime, step: CMTime, context: CIContext) async throws -> CIImage {
        func frame(_ pool: CVPixelBufferPool, at pts: CMTime, image: CIImage? = nil) throws -> VTFrameProcessorFrame {
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                  let buffer
            else { throw EnhancementError.buffer }
            if let image {
                if #available(macOS 26, *), config is VTSuperResolutionScalerConfiguration {
                    try context.renderVideoFrame(image, to: buffer)
                } else {
                    context.render(image, to: buffer)
                }
            }
            guard let frame = VTFrameProcessorFrame(buffer: buffer, presentationTimeStamp: pts)
            else { throw EnhancementError.buffer }
            return frame
        }
        let parameters: (any VTFrameProcessorParameters)?
        let output: VTFrameProcessorFrame
        if config is VTFrameRateConversionConfiguration {
            guard let next else { return image }
            let first, second: VTFrameProcessorFrame
            let mode: VTFrameRateConversionParameters.SubmissionMode
            if let prior = references, prior.time < time, prior.first.presentationTimeStamp == start {
                (first, second) = (prior.first, prior.second)
                mode = .sequentialReferencesUnchanged
            } else {
                if let prior = references, prior.second.presentationTimeStamp == start {
                    first = prior.second
                    mode = .sequential
                } else {
                    first = try frame(sourcePool, at: start, image: image)
                    mode = .random
                }
                second = try frame(sourcePool, at: start + step, image: next)
            }
            output = try frame(outputPool, at: time)
            parameters = VTFrameRateConversionParameters(sourceFrame: first, nextFrame: second, opticalFlow: nil,
                interpolationPhase: [phase], submissionMode: mode, destinationFrames: [output])
        } else if #available(macOS 26, *) {
            let input = try frame(sourcePool, at: time, image: image)
            if let sequence {
                let interval = interpolated ? CMTime(value: 1, timescale: 60) : step
                let prior = previous.flatMap { $0.input.presentationTimeStamp + interval == time ? $0 : nil }
                previous = nil
                return try await sequence.upscale(input.buffer, source: image, context: context, hasReference: prior != nil) { independent in
                    let reference = independent ? nil : prior
                    let destination = try frame(self.outputPool, at: time)
                    let parameters = VTSuperResolutionScalerParameters(sourceFrame: input, previousFrame: reference?.input,
                        previousOutputFrame: reference?.output, opticalFlow: nil, submissionMode: reference == nil ? .random : .sequential,
                        destinationFrame: destination)
                    try await self.submit(parameters)
                    if !independent { self.previous = (input, destination) }
                    return destination.buffer
                }
            }
            output = try frame(outputPool, at: time)
            parameters = VTLowLatencySuperResolutionScalerParameters(sourceFrame: input, destinationFrame: output)
        } else { throw EnhancementError.unsupported }
        references = nil
        try await submit(parameters)
        if let conversion = parameters as? VTFrameRateConversionParameters, let next = conversion.nextFrame {
            references = (conversion.sourceFrame, next, time)
        }
        return CIImage(cvPixelBuffer: output.buffer)
    }

    private func submit(_ parameters: (any VTFrameProcessorParameters)?) async throws {
        guard let parameters else { throw EnhancementError.buffer }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            processor.process(parameters: parameters) { _, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }
}
#endif
