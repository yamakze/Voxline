@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import Testing
import VoxlineCore
@testable import VoxlineMedia

@Suite("Native subtitle burn-in", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct SubtitleBurnInTests {
    @Test func longDialogueFitsPreviewAndExportsWithoutClippingTheSource() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalMediaStore(directory: directory.appendingPathComponent("access"))
        let inspector = MediaInspector()
        var item = try await fixture(store: store, inspector: inspector, directory: directory)
        try item.cues[0].replaceSourceText(with: String(repeating: "Very long dialogue with a complete ending. ", count: 30))
        item.cues[0].translation = .succeeded(text: String(repeating: "完整长句字幕，自动缩小字号。", count: 30), sourceRevision: 1)
        let options = BurnInOptions()
        let plan = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: store, inspector: inspector)
        defer { plan.releaseAccess() }
        let before = try await plan.preview(atMilliseconds: 500)
        let during = try await plan.preview(atMilliseconds: 1500)
        #expect(try Self.pixels(before) != Self.pixels(during))
        let destination = directory.appendingPathComponent("long.mp4")
        try await SubtitleBurnInExporter.export(plan, to: destination, codec: options.codec, quality: options.quality) { _ in }
        let output = try await inspector.inspect(destination)
        #expect(output.durationMilliseconds >= 3900)
        #expect(output.audioTracks.count == 1)
    }

    @Test func enhancementExportsWithoutCuesAndRendersSubtitlesAtOutputSize() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMediaStore(directory: root.appending(path: "access"))
        var item = try await fixture(store: store, inspector: MediaInspector(), directory: root, repeatCount: 6)
        let captions = item.cues
        item.cues = []
        var options = BurnInOptions()
        options.enhancement = .init()
        let plan = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: store)
        defer { plan.releaseAccess() }
        let source = try await plan.preview(atMilliseconds: 1000, original: true)
        let preview = try await plan.preview(atMilliseconds: 1000)
        #expect(preview.width == 2 * source.width && preview.height == 2 * source.height)
        #expect(try Self.pixels(preview).contains { $0 > 0 && $0 < 255 })
        let url = root.appending(path: "enhanced.mp4")
        try await SubtitleBurnInExporter.export(plan, to: url, codec: .h264, quality: .original, sampleStart: 1) { _ in }
        let asset = AVURLAsset(url: url)
        #expect(abs(try await asset.load(.duration).seconds - 5) < 0.1)
        let output = try #require(try await asset.loadTracks(withMediaType: .video).first)
        #expect(try await output.load(.naturalSize) == plan.renderSize)
        item.cues = captions
        options.enhancement?.subtitles = .burnedIn
        let subtitled = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: store)
        defer { subtitled.releaseAccess() }
        let rendered = try await subtitled.preview(atMilliseconds: 1000)
        #expect(try Self.pixels(rendered) != Self.pixels(preview))
    }

    @Test func enhancedSoftSubtitlesKeepTimingAndClipToTrialWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMediaStore(directory: root.appending(path: "access"))
        var item = try await fixture(store: store, inspector: MediaInspector(), directory: root, repeatCount: 8)
        item.cues = try [
            SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 500, sourceText: "Before"),
            SubtitleCue(id: UUID(), startMilliseconds: 1500, endMilliseconds: 2500, sourceText: "First"),
            SubtitleCue(id: UUID(), startMilliseconds: 6500, endMilliseconds: 7500, sourceText: "Last")
        ]
        var options = BurnInOptions()
        options.kind = .source
        options.enhancement = .init()
        options.enhancement?.subtitles = .embedded
        let plan = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: store)
        defer { plan.releaseAccess() }
        for trial in [true, false] {
            let url = root.appending(path: trial ? "trial.mp4" : "full.mp4")
            var progress = [Double]()
            try await SubtitleBurnInExporter.export(plan, to: url, codec: .h264, quality: .original,
                sampleStart: trial ? 2 : nil, languageTag: "en") { progress.append($0) }
            #expect(progress.last == 1 && progress == progress.sorted())
            let asset = AVURLAsset(url: url)
            let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
            #expect(try await video.load(.naturalSize) == plan.renderSize)
            #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
            let reader = SubtitleImportReader()
            let track = try #require(try await reader.tracks(in: url).first)
            #expect(track.language == "en")
            let cues = try await reader.readEmbeddedTrack(track.id, in: url)
            #expect(cues.map(\.text) == (trial ? ["First", "Last"] : ["Before", "First", "Last"]))
            #expect(cues.map(\.startMilliseconds) == (trial ? [0, 4500] : [0, 1500, 6500]))
            #expect(cues.map(\.endMilliseconds) == (trial ? [500, 5000] : [500, 2500, 7500]))
        }
    }

    @Test func anamorphicVideoHasMatchingPreviewAndEncodedFrameGeometry() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // The rightmost 10% is white. 720 × 480 with 32:27 pixels displays at 853⅓ × 480.
        let url = sourceURL.deletingLastPathComponent().appending(path: "anamorphic-480p.mov")
        let store = LocalMediaStore(directory: root.appending(path: "access"))
        let inspection = try await MediaInspector.shared.inspect(url)
        let identity = try inspection.identity(audioTrackID: #require(inspection.audioTracks.first).id)
        let cue = try SubtitleCue(id: UUID(), startMilliseconds: 50, endMilliseconds: 900, sourceText: "Caption")
        let item = TaskMediaItem(title: "anamorphic", kind: .video, source: .associated(identity), cues: [cue])
        try await store.save(mediaID: item.id, identity: identity, url: url)
        var options = BurnInOptions()
        options.kind = .source
        options.enhancement = .init()
        options.enhancement?.subtitles = .embedded
        // Exercise the 4× composition and H.264 pipeline even on hosts without the Apple model.
        options.enhancement?.settings.scale = 4
        let plan = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: store)
        defer { plan.releaseAccess() }
        #expect(plan.renderSize == CGSize(width: 3416, height: 1920))
        let preview = try await plan.preview(atMilliseconds: 500)
        let movie = root.appending(path: "sample.mp4")
        try await SubtitleBurnInExporter.export(plan, to: movie, codec: .h264, quality: .original, sampleStart: 0) { _ in }
        let frame = try await Self.outputFrame(movie, milliseconds: 500)
        for image in [preview, frame] {
            #expect(image.width == 3416 && image.height == 1920)
            let pixels = try Self.pixels(image)
            let row = image.width * (image.height / 2)
            let edge = pixels[(row + image.width * 95 / 100) * 4]
            let background = pixels[(row + image.width * 85 / 100) * 4]
            #expect(edge > 200)
            #expect(background < 32)
        }
    }

    @Test nonisolated func superResolutionRecoversBrokenHistoryAndPreservesRealBlackScenes() async throws {
        let context = CIContext()
        let rect = CGRect(x: 0, y: 0, width: 320, height: 180)
        let white = CIImage(color: .white).cropped(to: rect)
        let black = CIImage(color: .black).cropped(to: rect)
        func buffer(_ image: CIImage, format: OSType) throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int]()]
            try #require(CVPixelBufferCreate(nil, 320, 180, format, attributes as CFDictionary, &buffer) == kCVReturnSuccess)
            let frame = try #require(buffer)
            try context.renderVideoFrame(image, to: frame)
            return frame
        }
        let bright = try buffer(white, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let dark = try buffer(black, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let sequence = SuperResolutionSequence()
        var modes = [Bool]()
        let result = try await sequence.upscale(bright, source: white, context: context, hasReference: true) { independent in
            modes.append(independent)
            return independent ? bright : dark
        }
        #expect(result.pixelBuffer === bright)
        _ = try await sequence.upscale(bright, source: white, context: context, hasReference: true) { independent in
            modes.append(independent)
            return bright
        }
        #expect(modes == [false, true, true])
        sequence.begin()
        _ = try await sequence.upscale(dark, source: black, context: context, hasReference: false) { independent in
            modes.append(independent)
            return dark
        }
        #expect(modes == [false, true, true, false])
        await #expect(throws: EnhancementError.blackScaler) {
            try await sequence.upscale(bright, source: white, context: context, hasReference: false) { independent in
                modes.append(independent)
                return dark
            }
        }
        #expect(modes == [false, true, true, false, false])
        #expect(sequence.failure == .blackScaler)
        sequence.begin()
        #expect(sequence.failure == nil)
        await #expect(throws: EnhancementError.blackInput) {
            try await sequence.upscale(dark, source: white, context: context, hasReference: false) { _ in dark }
        }
        sequence.begin()
        let stills = SuperResolutionSequence(imageMode: VideoEnhancement().appleImageMode)
        var stillModes = [Bool]()
        await #expect(throws: EnhancementError.blackScaler) {
            try await stills.upscale(bright, source: white, context: context, hasReference: false) { independent in
                stillModes.append(independent)
                return dark
            }
        }
        #expect(stillModes == [true])
        let frame = try buffer(white, format: kCVPixelFormatType_32BGRA)
        try sequence.checkComposite(frame, image: white, context: context)
        #expect(sequence.visibleOutput)
        try context.renderVideoFrame(black, to: frame)
        #expect(throws: EnhancementError.blackComposite) {
            try sequence.checkComposite(frame, image: white, context: context)
        }
    }

    @Test func synchronizedRenderPreservesVisiblePixelsAcrossVideoBuffers() throws {
        let context = CIContext()
        let image = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
        var input = image
        for format in [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_32BGRA] {
            var buffer: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int]()]
            try #require(CVPixelBufferCreate(nil, 64, 64, format, attributes as CFDictionary, &buffer) == kCVReturnSuccess)
            let frame = try #require(buffer)
            try context.renderVideoFrame(input, to: frame)
            input = CIImage(cvPixelBuffer: frame)
        }
        let result = try #require(context.createCGImage(input, from: image.extent))
        #expect(try Self.pixels(result).allSatisfy { $0 > 220 })
    }

    @Test func superResolutionCheckDistinguishesBlackOutputFromBlackSource() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = LocalMediaStore(directory: root.appending(path: "access"))
        _ = try await fixture(store: store, inspector: MediaInspector(), directory: root, repeatCount: 1, motion: true)
        let sourceURL = root.appending(path: "input.mov")
        let source = AVURLAsset(url: sourceURL)
        let black = root.appending(path: "black.mp4")
        let export = try #require(AVAssetExportSession(asset: source, presetName: AVAssetExportPresetHighestQuality))
        export.videoComposition = try await AVMutableVideoComposition.videoComposition(with: source) { request in
            request.finish(with: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: request.renderSize)), context: nil)
        }
        try await export.export(to: black, as: .mp4)
        let range = CMTimeRange(start: .zero, duration: try await source.load(.duration))
        try await SubtitleBurnInExporter.verifySuperResolution(movie: sourceURL, source: sourceURL, range: range)
        try await SubtitleBurnInExporter.verifySuperResolution(movie: black, source: black, range: range)
        await #expect(throws: EnhancementError.blackRemux) {
            try await SubtitleBurnInExporter.verifySuperResolution(movie: black, source: sourceURL, range: range, beforeRemux: sourceURL)
        }
        await #expect(throws: EnhancementError.blackEncoding) {
            try await SubtitleBurnInExporter.verifySuperResolution(movie: black, source: sourceURL, range: range, beforeRemux: black, visibleOutput: true)
        }
        await #expect(throws: EnhancementError.blackFrames) {
            try await SubtitleBurnInExporter.verifySuperResolution(movie: black, source: sourceURL, range: range)
        }
    }

    @Test func irregularFrameSpacingRejectsOnlyInterpolation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMediaStore(directory: root.appending(path: "access"))
        let item = try await fixture(store: store, inspector: MediaInspector(), directory: root, repeatCount: 2, variableRate: true)
        var options = BurnInOptions()
        options.enhancement = .init()
        options.enhancement?.settings.interpolate = true
        await #expect(throws: EnhancementError.interpolation) {
            try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: store)
        }
        options.enhancement?.settings.interpolate = false
        let plan = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: store)
        defer { plan.releaseAccess() }
        _ = try await plan.preview(atMilliseconds: 1100)
    }

    @Test(.enabled(if: VideoEnhancement.supportsInterpolation)) func interpolatedMovieUsesRealIntermediateFrames() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMediaStore(directory: root.appending(path: "access"))
        let item = try await fixture(store: store, inspector: MediaInspector(), directory: root, repeatCount: 2, motion: true)
        var options = BurnInOptions()
        var enhancement = VideoEnhancement()
        enhancement.interpolate = true
        enhancement.scale = 1
        options.enhancement = .init()
        options.enhancement?.settings = enhancement
        let plan = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: store)
        defer { plan.releaseAccess() }
        let output = root.appending(path: "motion.mp4")
        try await SubtitleBurnInExporter.export(plan, to: output, codec: .h264, quality: .original) { _ in }
        let asset = AVURLAsset(url: output)
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        #expect(abs(try await video.load(.nominalFrameRate) - 60) < 0.01)
        let reader = try AVAssetReader(asset: asset)
        let frames = AVAssetReaderTrackOutput(track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(frames)
        try #require(reader.startReading())
        var centers: [Double] = []
        while let sample = frames.copyNextSampleBuffer(), centers.count < 12 {
            let pixels = try #require(CMSampleBufferGetImageBuffer(sample))
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
            let row = try #require(CVPixelBufferGetBaseAddress(pixels)).advanced(by: 180 * CVPixelBufferGetBytesPerRow(pixels))
            let white = (0..<640).filter { row.load(fromByteOffset: $0 * 4, as: UInt8.self) > 128 }
            try #require(!white.isEmpty)
            centers.append(Double(white.reduce(0, +)) / Double(white.count))
        }
        // The square moves eight pixels per input frame. A duplicated frame would move zero or eight.
        try #require(centers.count == 12)
        let steps = zip(centers, centers.dropFirst()).map { $1 - $0 }
        #expect(steps.filter { abs($0 - 4) < 2 }.count >= 6)
    }

    private var sourceURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VoxlineMediaTests/Fixtures/multi-audio.mov")
    }

    private func fixture(store: LocalMediaStore, inspector: MediaInspector, directory: URL,
                         rotated: Bool = false, repeatCount: Int = 4, colorPrimaries: String? = nil, motion: Bool = false,
                         variableRate: Bool = false) async throws -> TaskMediaItem {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("input.mov")
        let asset = AVURLAsset(url: sourceURL)
        let composition = AVMutableComposition()
        for source in try await asset.loadTracks(withMediaType: .video) + asset.loadTracks(withMediaType: .audio) {
            let track = try #require(composition.addMutableTrack(withMediaType: source.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid))
            let range = try await source.load(.timeRange)
            for index in 0..<repeatCount { try track.insertTimeRange(range, of: source, at: CMTime(value: Int64(index), timescale: 1)) }
            if source.mediaType == .video {
                if variableRate {
                    track.scaleTimeRange(CMTimeRange(start: CMTime(seconds: 1, preferredTimescale: 600), duration: range.duration),
                                         toDuration: CMTimeMultiply(range.duration, multiplier: 2))
                }
                let size = try await source.load(.naturalSize)
                track.preferredTransform = rotated ? CGAffineTransform(a: 0, b: 2, c: -1, d: 0, tx: size.height, ty: 0)
                    : try await source.load(.preferredTransform)
            }
        }
        let session = try #require(AVAssetExportSession(asset: composition,
            presetName: colorPrimaries == nil && !motion ? AVAssetExportPresetPassthrough : AVAssetExportPresetHighestQuality))
        if motion {
            let video = try await AVMutableVideoComposition.videoComposition(with: composition) { request in
                let x = 64 + 240 * request.compositionTime.seconds
                let box = CIImage(color: .white).cropped(to: CGRect(x: x, y: 100, width: 72, height: 160))
                request.finish(with: box.composited(over: CIImage(color: .black))
                    .cropped(to: CGRect(x: 0, y: 0, width: 640, height: 360)), context: nil)
            }
            video.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
            video.frameDuration = CMTime(value: 1, timescale: 30)
            video.renderSize = CGSize(width: 640, height: 360)
            session.videoComposition = video
        }
        if let colorPrimaries {
            let videoComposition = try await AVMutableVideoComposition.videoComposition(with: composition) { request in
                request.finish(with: request.sourceImage.cropped(to: CGRect(origin: .zero, size: request.renderSize)), context: nil)
            }
            videoComposition.colorPrimaries = colorPrimaries
            videoComposition.colorTransferFunction = kCVImageBufferTransferFunction_ITU_R_709_2 as String
            videoComposition.colorYCbCrMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
            session.videoComposition = videoComposition
        }
        try await session.export(to: url, as: .mov)
        let inspection = try await inspector.inspect(url)
        let identity = try inspection.identity(audioTrackID: #require(inspection.audioTracks.last).id)
        var cue = try SubtitleCue(id: UUID(), startMilliseconds: 1000, endMilliseconds: 2000, sourceText: "Hello\nVoxline")
        cue.translation = .succeeded(text: "你好\n字幕", sourceRevision: cue.sourceRevision)
        let item = TaskMediaItem(title: "Burn-in test", kind: .video, source: .associated(identity), status: .completed, cues: [cue])
        try await store.save(mediaID: item.id, identity: identity, url: url)
        return item
    }

    nonisolated private static func pixels(_ image: CGImage) throws -> [UInt8] {
        var result = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try result.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return result
    }

    @Test func actualExportKeepsSelectedAudioTimingGeometryCodecAndDrawsOnlyActiveSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalMediaStore(directory: directory.appendingPathComponent("access"))
        let inspector = MediaInspector()
        var item = try await fixture(store: store, inspector: inspector, directory: directory)
        var next = try SubtitleCue(id: UUID(), startMilliseconds: 2000, endMilliseconds: 2400, sourceText: "Next cue")
        next.translation = .succeeded(text: "下一句", sourceRevision: next.sourceRevision)
        item.cues.append(next)
        var options = BurnInOptions()
        options.fontSize = 48
        let plan = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: store, inspector: inspector)
        defer { plan.releaseAccess() }
        let audio = try #require(try await plan.asset.loadTracks(withMediaType: .audio).first)
        let segments = try await audio.load(.segments)
        #expect((segments.first as? AVCompositionTrackSegment)?.sourceTrackID == item.media?.audioTrackID)
        let before = try await plan.preview(atMilliseconds: 500)
        let during = try await plan.preview(atMilliseconds: 1500)
        let boundary = try await plan.preview(atMilliseconds: 2000)
        let second = try await plan.preview(atMilliseconds: 2250)
        let after = try await plan.preview(atMilliseconds: 2500)
        let repeated = try await plan.preview(atMilliseconds: 1500)
        let compact = try await plan.preview(atMilliseconds: 1500, maximumSize: CGSize(width: 16, height: 16))
        #expect(compact.width <= 16 && compact.height <= 16)
        #expect(compact.width < during.width || compact.height < during.height)
        var secondOnly = item
        secondOnly.cues = [next]
        let secondPlan = try await SubtitleBurnInExporter.composition(for: secondOnly, options: options, mediaStore: store, inspector: inspector)
        defer { secondPlan.releaseAccess() }
        let referenceBoundary = try await secondPlan.preview(atMilliseconds: 2000)
        #expect(try Self.pixels(boundary) == Self.pixels(referenceBoundary))
        #expect(try Self.pixels(during) != Self.pixels(second))
        #expect(try Self.pixels(during) == Self.pixels(repeated))
        #expect(before.width == during.width && before.height == during.height)
        #expect(try Self.pixels(before) != Self.pixels(during))
        #expect(try Self.pixels(before) == Self.pixels(after))
        let destination = directory.appendingPathComponent("output.mp4")
        var progress: [Double] = []
        try await SubtitleBurnInExporter.export(plan, to: destination, codec: options.codec, quality: options.quality) { progress.append($0) }
        #expect(progress.last == 1)
        let exported = try await inspector.inspect(destination)
        #expect(exported.audioTracks.count == 1)
        #expect(abs(exported.durationMilliseconds - 4000) < 100)
        let asset = AVURLAsset(url: destination)
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let format = try #require(try await video.load(.formatDescriptions).first)
        #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264)
        #expect(try await video.load(.naturalSize) == plan.renderSize)
        #expect(try await video.load(.preferredTransform) == .identity)
        #expect(abs(try await video.load(.nominalFrameRate) - Float(1 / plan.videoComposition.frameDuration.seconds)) < 0.01)
        let outputAudioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(outputAudioTracks.count == 1)
        let outputAudioRange = try await #require(outputAudioTracks.first).load(.timeRange)
        let inputAudioRange = try await audio.load(.timeRange)
        #expect(abs(outputAudioRange.start.seconds - inputAudioRange.start.seconds) < 0.001)
        #expect(abs(outputAudioRange.end.seconds - inputAudioRange.end.seconds) < 0.001)
        let outputBefore = try await Self.outputFrame(destination, milliseconds: 500)
        let outputDuring = try await Self.outputFrame(destination, milliseconds: 1500)
        let outputAfter = try await Self.outputFrame(destination, milliseconds: 2500)
        #expect(try Self.pixels(outputBefore) != Self.pixels(outputDuring))
        // Lossy inter-frame compression can alter pixels slightly, even for identical input frames.
        let beforePixels = try Self.pixels(outputBefore)
        let afterPixels = try Self.pixels(outputAfter)
        let outsideDifference = zip(beforePixels, afterPixels).map { abs(Int($0) - Int($1)) }.reduce(0, +)
        #expect(Double(outsideDifference) / Double(beforePixels.count) < 5)
        let existing = try Data(contentsOf: destination)
        await #expect(throws: VideoExportFileError.fileAlreadyExists) {
            try await SubtitleBurnInExporter.export(plan, to: destination, codec: options.codec, quality: options.quality) { _ in }
        }
        #expect(try Data(contentsOf: destination) == existing)
        // Encoding is chosen at export; changing it reuses the same subtitle composition.
        options.codec = .hevc
        options.quality = .fullHD
        try await SubtitleBurnInExporter.export(plan, to: destination, codec: options.codec, quality: options.quality, allowOverwrite: true) { _ in }
        #expect(FileManager.default.fileExists(atPath: destination.path))
        let reencoded = AVURLAsset(url: destination)
        let reencodedVideo = try #require(try await reencoded.loadTracks(withMediaType: .video).first)
        let reencodedFormat = try #require(try await reencodedVideo.load(.formatDescriptions).first)
        #expect(CMFormatDescriptionGetMediaSubType(reencodedFormat) == kCMVideoCodecType_HEVC)
        let cancelled = Task { @MainActor in
            try Task.checkCancellation()
            try await SubtitleBurnInExporter.export(plan, to: directory.appendingPathComponent("cancelled.mp4"), codec: options.codec, quality: options.quality) { _ in }
        }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("cancelled.mp4").path))
    }

    @Test func portraitOutputMatchesPreviewAndCancellingDuringExportPreservesExistingFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalMediaStore(directory: directory.appendingPathComponent("access"))
        let inspector = MediaInspector()
        var item = try await fixture(store: store, inspector: inspector, directory: directory, rotated: true, repeatCount: 600)
        item.cues = try SubtitleTimeOffset.shifted(item.cues, by: 1000, withinDuration: 600000)
        var options = BurnInOptions()
        options.kind = .translation
        options.codec = .hevc
        let plan = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: store, inspector: inspector)
        defer { plan.releaseAccess() }
        let preview = try await plan.preview(atMilliseconds: 2500)
        #expect(preview.height > preview.width)
        let destination = directory.appendingPathComponent("portrait.mp4")
        try await SubtitleBurnInExporter.export(plan, to: destination, codec: options.codec, quality: options.quality) { _ in }
        let image = try await Self.outputFrame(destination, milliseconds: 2500)
        #expect(image.width == preview.width && image.height == preview.height)
        let asset = AVURLAsset(url: destination)
        let format = try #require(try await asset.loadTracks(withMediaType: .video).first?.load(.formatDescriptions).first)
        #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC)
        let before = try Data(contentsOf: destination)
        var exportTask: Task<Void, Error>?
        var sawExportProgress = false
        exportTask = Task { @MainActor in
            try await SubtitleBurnInExporter.export(plan, to: destination, codec: options.codec, quality: options.quality, allowOverwrite: true) { value in
                if value < 1 { sawExportProgress = true; exportTask?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await exportTask?.value }
        #expect(sawExportProgress)
        #expect(try Data(contentsOf: destination) == before)
    }

    @Test func translatedSnapshotValidationAndOriginalFileProtection() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalMediaStore(directory: directory)
        let inspector = MediaInspector()
        var item = try await fixture(store: store, inspector: inspector, directory: directory)
        try item.cues[0].replaceSourceText(with: "Edited original")
        let translatedPlan = try await SubtitleBurnInExporter.composition(for: item, options: BurnInOptions(), mediaStore: store, inspector: inspector)
        translatedPlan.releaseAccess()
        var options = BurnInOptions()
        options.kind = .source
        let plan = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: store, inspector: inspector)
        defer { plan.releaseAccess() }
        let hardlink = directory.appendingPathComponent("source.mp4")
        try FileManager.default.linkItem(at: plan.sourceURL, to: hardlink)
        await #expect(throws: VideoExportFileError.sourceIsOutput) {
            try await SubtitleBurnInExporter.export(plan, to: hardlink, codec: options.codec, quality: options.quality, allowOverwrite: true) { _ in }
        }
        #expect(try Data(contentsOf: hardlink) == Data(contentsOf: plan.sourceURL))
        item = TaskMediaItem(title: item.title, kind: .audio, source: item.source, cues: item.cues)
        await #expect(throws: EnhancementError.videoRequired) {
            _ = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: store, inspector: inspector)
        }
    }

    nonisolated private static func outputFrame(_ url: URL, milliseconds: Int64) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(value: milliseconds, timescale: 1000)).image
    }

    @Test func wideGamutTaggedVideoIsRejectedBeforeCreatingBurnInComposition() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalMediaStore(directory: directory.appendingPathComponent("access"))
        let inspector = MediaInspector()
        let item = try await fixture(store: store, inspector: inspector, directory: directory,
                                     colorPrimaries: kCVImageBufferColorPrimaries_P3_D65 as String)
        let source = AVURLAsset(url: directory.appendingPathComponent("input.mov"))
        let video = try #require(try await source.loadTracks(withMediaType: .video).first)
        let format = try #require(try await video.load(.formatDescriptions).first)
        #expect(CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String
            == kCVImageBufferColorPrimaries_P3_D65 as String)
        await #expect(throws: EnhancementError.unsupportedColor) {
            _ = try await SubtitleBurnInExporter.composition(for: item, options: BurnInOptions(), mediaStore: store, inspector: inspector)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXLINE_BURN_IN_SAMPLE"] != nil))
    func realSampleProducesThreeSubtitledVideosFromReviewedText() async throws {
        let environment = ProcessInfo.processInfo.environment
        let source = URL(fileURLWithPath: try #require(environment["VOXLINE_BURN_IN_SAMPLE"]))
        let document = URL(fileURLWithPath: try #require(environment["VOXLINE_BURN_IN_TASK"]))
        let directory = URL(fileURLWithPath: try #require(environment["VOXLINE_BURN_IN_OUTPUT"]))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let task = try TaskDocumentCodec.decode(Data(contentsOf: document))
        let reviewed = try #require(task.items.first)
        let inspector = MediaInspector()
        let inspection = try await inspector.inspect(source)
        let identity = try inspection.identity(audioTrackID: #require(inspection.audioTracks.first).id)
        let cues = reviewed.cues.filter { $0.endMilliseconds <= identity.durationMilliseconds }
        let inputAsset = AVURLAsset(url: source)
        let inputAudio = try #require(try await inputAsset.loadTracks(withMediaType: .audio)
            .first { $0.trackID == identity.audioTrackID })
        let inputAudioRange = try await inputAudio.load(.timeRange)
        #expect(!cues.isEmpty && cues.allSatisfy(\.hasTranslation))
        let item = TaskMediaItem(title: "S001 已校对短视频", kind: .video, source: .associated(identity), status: .completed, cues: cues)
        let store = LocalMediaStore(directory: directory.appendingPathComponent("access"))
        try await store.save(mediaID: item.id, identity: identity, url: source)
        var results: [[String: String]] = []
        for kind in [SRTOutputKind.source, .translation, .bilingual] {
            var options = BurnInOptions()
            options.kind = kind
            let plan = try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: store, inspector: inspector)
            defer { plan.releaseAccess() }
            let filename = "S001-\(kind.rawValue).mp4"
            let output = directory.appendingPathComponent(filename)
            let started = ContinuousClock.now
            try await SubtitleBurnInExporter.export(plan, to: output, codec: options.codec, quality: options.quality, allowOverwrite: true) { _ in }
            let elapsed = started.duration(to: .now)
            let result = try await inspector.inspect(output)
            #expect(abs(result.durationMilliseconds - inspection.durationMilliseconds) < 100)
            #expect(result.audioTracks.count == 1)
            let exported = AVURLAsset(url: output)
            let outputAudio = try #require(try await exported.loadTracks(withMediaType: .audio).first)
            let outputAudioRange = try await outputAudio.load(.timeRange)
            #expect(abs(outputAudioRange.start.seconds - inputAudioRange.start.seconds) < 0.001)
            #expect(abs(outputAudioRange.end.seconds - inputAudioRange.end.seconds) < 0.001)
            let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
            results.append(["output":filename,"elapsed":String(describing: elapsed),"bytes":String(describing:attributes[.size]!),
                            "frameSize":"\(plan.renderSize)","frameDuration":"\(plan.videoComposition.frameDuration.seconds)","cues":"\(cues.count)"])
        }
        try JSONEncoder().encode(results).write(to: directory.appendingPathComponent("metrics.json"), options: .atomic)
        var sampleItem = item
        sampleItem.status = .pending
        var sampleTask = ProcessingTask(title: "VXL-039 S001 烧录验收", items: [sampleItem])
        try sampleTask.recordStart()
        sampleTask.items[0].status = .completed
        try TaskDocumentCodec.encode(sampleTask).write(to: directory.appendingPathComponent("S001.voxline"),options: .atomic)
    }
}
