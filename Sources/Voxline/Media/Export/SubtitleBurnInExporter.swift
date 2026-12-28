#if os(macOS) || os(iOS)
@preconcurrency import AVFoundation
import CoreImage
import CoreText
import Foundation
import Synchronization
import VoxlineCore

public enum BurnInCodec: String, CaseIterable, Sendable {
    case h264, hevc
    public var label: String { self == .h264 ? "H.264" : "HEVC" }
}

public enum BurnInQuality: String, CaseIterable, Sendable {
    case original, fullHD
    public var label: String { self == .original ? String(localized: "源尺寸 · 最高质量", bundle: voxlineLocalizationBundle) : String(localized: "最高 1080p · 最高质量", bundle: voxlineLocalizationBundle) }
    func preset(codec: BurnInCodec) -> String {
        switch (codec, self) {
        case (.h264, .original): AVAssetExportPresetHighestQuality
        case (.hevc, .original): AVAssetExportPresetHEVCHighestQuality
        case (.h264, .fullHD): AVAssetExportPreset1920x1080
        case (.hevc, .fullHD): AVAssetExportPresetHEVC1920x1080
        }
    }
}

public struct BurnInOptions: Sendable, Equatable {
    public var kind: SRTOutputKind = .bilingual
    public struct EnhancedVideo: Sendable, Equatable {
        public var settings = VideoEnhancement()
        public enum Subtitles: Sendable { case none, embedded, burnedIn }
        public var subtitles: Subtitles = .none
        public init() {}
    }
    public var enhancement: EnhancedVideo?
    public var codec: BurnInCodec = .h264
    public var quality: BurnInQuality = .original
    /// Font size at a 1080-pixel canvas height; other dimensions scale proportionally.
    public var fontSize: Double = 36
    public init() {}
}

public enum BurnInError: LocalizedError, Equatable {
    case missingMedia, unsupportedEncoding
    case invalidOutput, failure(String)
    public var errorDescription: String? {
        switch self {
        case .missingMedia: String(localized: "本地媒体未关联，请先重新关联并确认音轨。", bundle: voxlineLocalizationBundle)
        case .unsupportedEncoding: String(localized: "系统不支持所选编码与质量，请选择其他输出设置。", bundle: voxlineLocalizationBundle)
        case .invalidOutput: String(localized: "导出文件的编码、尺寸、时长或音轨不符合所选输出。", bundle: voxlineLocalizationBundle)
        case .failure(let reason): String(localized: "视频导出失败：\(reason)", bundle: voxlineLocalizationBundle)
        }
    }
}

/// One immutable subtitle snapshot and one Core Image composition serve both preview and export.
@MainActor
public final class SubtitleBurnInPlan {
    public let asset: AVComposition
    public let videoComposition: AVVideoComposition
    public let sourceURL: URL
    public let renderSize: CGSize
    public let sourceSize: CGSize
    public let duration: CMTime
    fileprivate let sequence: SuperResolutionSequence?
    fileprivate let captions: SubtitleEmbeddingExporter.Captions?
    private let hasScopedAccess: Bool
    private var accessReleased = false
    private let mediaLease: ManagedMediaLease?

    fileprivate init(asset: AVComposition, videoComposition: AVVideoComposition, sourceSize: CGSize, sourceURL: URL,
         sequence: SuperResolutionSequence?, captions: SubtitleEmbeddingExporter.Captions?, duration: CMTime, hasScopedAccess: Bool, mediaLease: ManagedMediaLease?) {
        self.asset = asset
        self.videoComposition = videoComposition
        self.sourceURL = sourceURL
        self.renderSize = videoComposition.renderSize
        self.sourceSize = sourceSize
        self.sequence = sequence
        self.captions = captions
        self.duration = duration
        self.hasScopedAccess = hasScopedAccess
        self.mediaLease = mediaLease
    }

    public func releaseAccess() {
        if hasScopedAccess && !accessReleased { sourceURL.stopAccessingSecurityScopedResource() }
        mediaLease?.release()
        accessReleased = true
    }

    public func preview(atMilliseconds time: Int64, maximumSize: CGSize = .zero, original: Bool = false) async throws -> CGImage {
        // An interpolated composition includes an extra offset track. Compare against the original asset.
        let previewAsset: AVAsset = original ? AVURLAsset(url: sourceURL) : asset
        let generator = AVAssetImageGenerator(asset: previewAsset)
        if original {
            generator.videoComposition = try await AVMutableVideoComposition.videoComposition(with: previewAsset) { request in
                request.finish(with: request.sourceImage.cropped(to: CGRect(origin: .zero, size: request.renderSize)), context: nil)
            }
        } else {
            generator.videoComposition = videoComposition
        }
        generator.maximumSize = maximumSize
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let frame = try await withTaskCancellationHandler {
            do { return try await generator.image(at: CMTime(value: time, timescale: 1000)) }
            catch {
                try Task.checkCancellation()
                if !original, let failure = sequence?.failure { throw failure }
                throw error
            }
        } onCancel: { generator.cancelAllCGImageGeneration() }
        try Task.checkCancellation()
        return frame.image
    }
}

public enum SubtitleBurnInExporter {
    // The second track can represent the next sample only when presentation times are evenly spaced.
    @concurrent
    private static func verifyFrameSpacing(_ track: AVAssetTrack, range: CMTimeRange, step: CMTime) async throws {
        // A time-scaled edit can still expose regularly spaced encoded samples through the cursor.
        let segments = try await track.load(.segments)
        guard segments.allSatisfy({ !$0.isEmpty && $0.timeMapping.source.duration == $0.timeMapping.target.duration }),
              let cursor = track.makeSampleCursor(presentationTimeStamp: range.start),
              cursor.presentationTimeStamp == range.start else { throw EnhancementError.interpolation }
        var expected = range.start
        while cursor.stepInPresentationOrder(byCount: 1) == 1 {
            try Task.checkCancellation()
            expected = expected + step
            guard cursor.presentationTimeStamp == expected else { throw EnhancementError.interpolation }
        }
        guard expected + step >= range.end else { throw EnhancementError.interpolation }
    }

    @MainActor
    public static func composition(for item: TaskMediaItem, options: BurnInOptions,
                                   mediaStore: LocalMediaStore = .shared,
                                   inspector: MediaInspector = .shared, downloadModel: Bool = false) async throws -> SubtitleBurnInPlan {
        guard item.kind == .video else { throw EnhancementError.videoRequired }
        guard let identity = item.media,
              let bookmark = try await mediaStore.resolve(mediaID: item.id, identity: identity) else {
            throw BurnInError.missingMedia
        }
        let access = bookmark.url.startAccessingSecurityScopedResource()
        let lease = ManagedMediaStore.shared.acquireLease(for: bookmark)
        var retained = false
        defer {
            if access && !retained { bookmark.url.stopAccessingSecurityScopedResource() }
            if !retained { lease?.release() }
        }
        let inspection = try await inspector.inspect(bookmark.url)
        try inspection.requireDecodableVideo()
        guard identity.matchesContent(of: try inspection.identity(audioTrackID: identity.audioTrackID)) else {
            throw DomainValidationError.differentMedia
        }
        var renderer: BurnInTextRenderer?
        var captions: SubtitleEmbeddingExporter.Captions?
        switch options.enhancement?.subtitles ?? .burnedIn {
        case .none: break
        case .embedded:
            captions = try SubtitleEmbeddingExporter.Captions(cues: SubtitleCue.clampedToMedia(item.cues, media: identity), kind: options.kind)
        case .burnedIn:
            guard !item.cues.isEmpty else { throw SubtitleExportError.emptyCues }
            guard options.fontSize.isFinite, options.fontSize > 0 else { throw EnhancementError.invalidGeometry }
            let cues = try SubtitleCue.clampedToMedia(item.cues, media: identity)
            renderer = try BurnInTextRenderer(cues: cues, options: options)
        }
        let source = AVURLAsset(url: bookmark.url)
        guard let video = try await source.loadTracks(withMediaType: .video).first,
              let audio = try await source.loadTracks(withMediaType: .audio).first(where: { $0.trackID == identity.audioTrackID }) else {
            throw EnhancementError.videoRequired
        }
        try await VideoEnhancement.requireSDR(video)
        let composition = AVMutableComposition()
        var videoID = kCMPersistentTrackID_Invalid
        for track in [video, audio] {
            guard let output = composition.addMutableTrack(withMediaType: track.mediaType,
                                                           preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw BurnInError.unsupportedEncoding
            }
            let range = try await track.load(.timeRange)
            try output.insertTimeRange(range, of: track, at: range.start)
            if track.mediaType == .video {
                output.preferredTransform = try await track.load(.preferredTransform)
                videoID = output.trackID
            }
        }
        let duration = try await composition.load(.duration)
        let videoComposition: AVVideoComposition
        let sourceSize: CGSize
        var sequence: SuperResolutionSequence?
        if let enhancement = options.enhancement?.settings {
            let range = try await video.load(.timeRange)
            let step = try await video.load(.minFrameDuration)
            var nextID: CMPersistentTrackID?
            if enhancement.interpolate {
                // A second track advances the same source by one frame. Both references remain
                // available for nonsequential requests, including seeking the comparison preview.
                guard step.seconds > 1.0 / 60, step < range.duration,
                      let next = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                else { throw EnhancementError.interpolation }
                try await verifyFrameSpacing(video, range: range, step: step)
                try next.insertTimeRange(CMTimeRange(start: range.start + step, end: range.end), of: video, at: range.start)
                nextID = next.trackID
            }
            let instruction = try await EnhancementInstruction(track: video, sourceID: videoID, duration: duration, range: range, step: step,
                nextID: nextID, options: enhancement, mode: .export(downloadModel: downloadModel), overlay: renderer?.frame)
            videoComposition = instruction.composition()
            sourceSize = instruction.size
            sequence = instruction.sequence
        } else {
            guard let renderer else { throw SubtitleExportError.emptyCues }
            let context = CIContext(options: [.cacheIntermediates: false])
            videoComposition = try await AVMutableVideoComposition.videoComposition(with: composition) { request in
                do {
                    // AVFoundation supplies a clamped CI image with an infinite extent.
                    let sourceFrame = request.sourceImage.cropped(to: CGRect(origin: .zero, size: request.renderSize))
                    let frame = try renderer.frame(source: sourceFrame, time: request.compositionTime.seconds)
                    request.finish(with: frame, context: context)
                } catch { request.finish(with: error) }
            }
            sourceSize = videoComposition.renderSize
        }
        let size = videoComposition.renderSize
        let frameDuration = videoComposition.frameDuration
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              frameDuration.isValid, frameDuration.seconds.isFinite, frameDuration.seconds > 0 else {
            throw EnhancementError.invalidGeometry
        }
        try Task.checkCancellation()
        retained = true
        return SubtitleBurnInPlan(asset: composition, videoComposition: videoComposition, sourceSize: sourceSize,
                                  sourceURL: bookmark.url, sequence: sequence,
                                  captions: captions, duration: duration, hasScopedAccess: access, mediaLease: lease)
    }

    /// Decode the final MP4, including any subtitle remux. A dark scene in both movies is valid.
    @concurrent
    static func verifySuperResolution(movie: URL, source: URL, range: CMTimeRange,
                                      beforeRemux: URL? = nil, visibleOutput: Bool = false) async throws {
        func generator(_ url: URL) -> AVAssetImageGenerator {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.maximumSize = CGSize(width: 96, height: 96)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            return generator
        }
        func peak(_ generator: AVAssetImageGenerator, at time: CMTime) async throws -> UInt8 {
            try Task.checkCancellation()
            let image = try await generator.image(at: time).image
            return try image.peakGray()
        }
        let output = generator(movie)
        let original = generator(source)
        let offsets = [0.15, 0.5, 0.85].map { CMTimeMultiplyByFloat64(range.duration, multiplier: $0) }
        var visible = 0
        for offset in offsets {
            if try await peak(output, at: offset) > 6 { return }
            if try await peak(original, at: range.start + offset) > 32 { visible += 1 }
        }
        guard visible >= 2 else { return }
        // Inspect the same offsets before subtitle embedding only if the finished MP4 is black.
        if let beforeRemux {
            let encoded = generator(beforeRemux)
            for offset in offsets {
                if try await peak(encoded, at: offset) > 6 { throw EnhancementError.blackRemux }
            }
        }
        throw visibleOutput ? EnhancementError.blackEncoding : EnhancementError.blackFrames
    }

    @MainActor
    public static func export(_ plan: SubtitleBurnInPlan, to destination: URL, codec: BurnInCodec, quality: BurnInQuality,
                              allowOverwrite: Bool = false, sampleStart: Double? = nil, languageTag: String = "und",
                              progress: @escaping @MainActor @Sendable (Double) -> Void) async throws {
        let outputFile = try VideoExportDestination(destination: destination, source: plan.sourceURL, allowOverwrite: allowOverwrite)
        try Task.checkCancellation()
        let preset = quality.preset(codec: codec)
        guard await AVAssetExportSession.compatibility(ofExportPreset: preset, with: plan.asset, outputFileType: .mp4),
              let session = AVAssetExportSession(asset: plan.asset, presetName: preset) else {
            throw BurnInError.unsupportedEncoding
        }
        session.videoComposition = plan.videoComposition
        var exportRange = CMTimeRange(start: .zero, duration: plan.duration)
        if let sampleStart {
            let length = min(plan.duration.seconds, 5)
            let start = min(max(0, sampleStart), plan.duration.seconds - length)
            exportRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                      duration: CMTime(seconds: length, preferredTimescale: 600))
            session.timeRange = exportRange
        }
        // Process the selected audio instead of passing through AAC packets with trimmed boundaries.
        guard let selectedAudio = try await plan.asset.loadTracks(withMediaType: .audio).first else {
            throw BurnInError.invalidOutput
        }
        let expectedAudioRange = try await selectedAudio.load(.timeRange).intersection(exportRange)
        let audioParameters = AVMutableAudioMixInputParameters(track: selectedAudio)
        audioParameters.setVolume(1, at: .zero)
        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = [audioParameters]
        session.audioMix = audioMix
        let temporary = plan.captions == nil ? outputFile.temporaryURL :
            outputFile.temporaryURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".mp4")
        let encodingWeight = plan.captions == nil ? 1.0 : 0.95
        let monitor = Task { @MainActor in
            for await state in session.states(updateInterval: 0.2) {
                if case .exporting(let value) = state, !Task.isCancelled { progress(value.fractionCompleted * encodingWeight) }
            }
        }
        let cancelExport: @MainActor @Sendable () -> Void = { session.cancelExport() }
        defer { monitor.cancel() }
        do {
            try Task.checkCancellation()
            try await withTaskCancellationHandler {
                try await session.export(to: temporary, as: .mp4)
            } onCancel: { Task { @MainActor in cancelExport() } }
            try Task.checkCancellation()
            let exported = AVURLAsset(url: temporary)
            let (video, audio) = try await outputFile.validatedTracks(in: exported, duration: exportRange.duration.seconds, invalid: BurnInError.invalidOutput)
            let formats = try await video.load(.formatDescriptions)
            let expectedCodec = codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
            let actualSize = try await video.load(.naturalSize)
            let actualAudioRange = try await audio.load(.timeRange)
            guard formats.allSatisfy({ CMFormatDescriptionGetMediaSubType($0) == expectedCodec }),
                  !formats.isEmpty,
                  abs(actualAudioRange.duration.seconds - expectedAudioRange.duration.seconds) < 0.5,
                  actualSize.width > 0, actualSize.height > 0 else { throw BurnInError.invalidOutput }
            if quality == .original {
                guard abs(actualSize.width - plan.renderSize.width) < 2,
                      abs(actualSize.height - plan.renderSize.height) < 2 else { throw BurnInError.invalidOutput }
            }
            if let captions = plan.captions {
                monitor.cancel()
                try await SubtitleEmbeddingExporter.remux(captions, sourceURL: temporary, audioTrackID: audio.trackID,
                    outputFile: outputFile, languageTag: languageTag,
                    startMilliseconds: Int64((exportRange.start.seconds * 1000).rounded())) { fraction in
                        progress(encodingWeight + (1 - encodingWeight) * fraction)
                    }
            }
            if let sequence = plan.sequence {
                try await verifySuperResolution(movie: outputFile.temporaryURL, source: plan.sourceURL, range: exportRange,
                    beforeRemux: plan.captions == nil ? nil : temporary, visibleOutput: sequence.visibleOutput)
            }
            try outputFile.publish()
            progress(1)
        } catch {
            session.cancelExport()
            try outputFile.discard(after: plan.sequence?.failure ?? error, failure: BurnInError.failure)
        }
    }
}

/// Core Text lays out the active interval on the render thread; one overlay is retained.
final class BurnInTextRenderer: @unchecked Sendable {
    private struct CacheState: @unchecked Sendable {
        var indices: [Int] = []
        var size: CGSize = .zero
        var overlay: CIImage?
        var fonts: [Double: CTFont] = [:]
    }

    private let texts: [String]
    private let timeline: SubtitleTimeline
    private let baseFontSize: Double
    private let cache = Mutex(CacheState())
    private let paragraphStyle: CTParagraphStyle
    private let textColor = CGColor(gray: 1, alpha: 1)

    init(cues: [SubtitleCue], options: BurnInOptions) throws {
        texts = try cues.map { try SubtitleExporter.subtitleText(for: $0, kind: options.kind) }
        baseFontSize = options.fontSize
        timeline = SubtitleTimeline(cues: cues)
        var alignment = CTTextAlignment.center
        paragraphStyle = withUnsafePointer(to: &alignment) {
            CTParagraphStyleCreate([CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: $0)], 1)
        }
    }

    func frame(source: CIImage, time: Double) throws -> CIImage {
        guard let interval = timeline.interval(atMilliseconds: Int64((time * 1000).rounded(.down))) else { return source }
        let overlay: CIImage = try cache.withLock { state in
            let size = source.extent.size
            if state.indices != interval.cueIndices || state.size != size {
                let text = interval.cueIndices.map { texts[$0] }.joined(separator: "\n")
                let (frame, width, height, padding) = try layout(text: text, size: size, fonts: &state.fonts)
                guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                    throw BurnInError.failure(String(localized: "无法分配字幕绘制缓冲。", bundle: voxlineLocalizationBundle))
                }
                // Semi-transparent backing keeps subtitles legible over bright video frames.
                context.setFillColor(CGColor(gray: 0, alpha: 0.72))
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.translateBy(x: padding, y: padding)
                CTFrameDraw(frame, context)
                guard let image = context.makeImage() else { throw BurnInError.failure(String(localized: "无法生成字幕图像。", bundle: voxlineLocalizationBundle)) }
                // 5% bottom safe margin avoids player scrubber and overscan overlap.
                state.overlay = CIImage(cgImage: image).transformed(by: CGAffineTransform(
                    translationX: source.extent.midX - Double(width) / 2,
                    y: source.extent.minY + size.height * 0.05))
                state.indices = interval.cueIndices
                state.size = size
            }
            guard let overlay = state.overlay else { throw BurnInError.failure(String(localized: "字幕图像未生成。", bundle: voxlineLocalizationBundle)) }
            return overlay
        }
        return overlay.composited(over: source).cropped(to: source.extent)
    }

    private func layout(text: String, size: CGSize, fonts: inout [Double: CTFont]) throws -> (CTFrame, Int, Int, Double) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              size.width < Double(Int.max), size.height < Double(Int.max) else { throw EnhancementError.invalidGeometry }
        // Scale configured 1080p-reference font size proportionally to target frame height.
        var fontSize = baseFontSize * size.height / 1080
        let width = Int((size.width * 0.9).rounded(.down))
        // Long dialogue uses the same complete, fitted layout in preview and export; shrink by 15% per step until it fits within 80% height.
        while fontSize > 0 {
            let padding = min(max(2, fontSize * 0.35), size.height * 0.05)
            let availableWidth = Double(width) - 2 * padding
            guard availableWidth > 0 else { throw EnhancementError.invalidGeometry }
            let font: CTFont
            if let cached = fonts[fontSize] {
                font = cached
            } else {
                // PingFangSC-Regular provides consistent CJK and Latin metrics across macOS and iOS Core Text.
                font = CTFontCreateWithName("PingFangSC-Regular" as CFString, fontSize, nil)
                fonts[fontSize] = font
            }
            let attributed = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): textColor,
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraphStyle
            ])
            let framesetter = CTFramesetterCreateWithAttributedString(attributed)
            let measured = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(location: 0, length: attributed.length), nil,
                CGSize(width: availableWidth, height: .greatestFiniteMagnitude), nil)
            guard measured.height.isFinite else { throw EnhancementError.invalidGeometry }
            let height = Int(ceil(measured.height + padding * 2 + 1))
            if height > 0, Double(height) <= size.height * 0.8 {
                let path = CGPath(rect: CGRect(x: 0, y: 0, width: availableWidth, height: Double(height) - 2 * padding), transform: nil)
                let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: attributed.length), path, nil)
                if CTFrameGetVisibleStringRange(frame).length == attributed.length {
                    return (frame, width, height, padding)
                }
            }
            fontSize *= 0.85
            if fontSize < 0.1 { throw EnhancementError.invalidGeometry }
        }
        throw EnhancementError.invalidGeometry
    }
}

#endif
