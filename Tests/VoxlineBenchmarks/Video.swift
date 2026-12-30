@preconcurrency import AVFoundation
import CoreImage
import Foundation
import Testing
import VoxlineCore
import VoxlineMedia

// Resolution-independent target: moving edges, fine stripes and a smooth ramp.
private func targetFrame(seconds: Double) -> CIImage {
    let bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let ramp = CIFilter(name: "CILinearGradient", parameters: [
        "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 1920, y: 1080),
        "inputColor0": CIColor.black, "inputColor1": CIColor.white
    ])!.outputImage!
    let stripes = CIFilter(name: "CIStripesGenerator", parameters: [
        "inputWidth": 4, "inputSharpness": 0.8, "inputColor0": CIColor.white, "inputColor1": CIColor.black
    ])!.outputImage!.cropped(to: CGRect(x: 0, y: 180, width: 480, height: 720))
    let board = CIFilter(name: "CICheckerboardGenerator", parameters: ["inputWidth": 35])!.outputImage!
        .cropped(to: CGRect(x: 0, y: 300, width: 360, height: 480))
        .transformed(by: CGAffineTransform(translationX: 960 + 390 * sin(seconds * 2), y: 0))
    return board.composited(over: stripes.composited(over: ramp)).cropped(to: bounds)
}

extension Benchmark {
    func videoFixture() async throws -> (TaskMediaItem, LocalMediaStore) {
        let url: URL
        if env["MEDIA"] == nil {
            // Reuse the checked-in one-second movie, with enough samples for a five-second trial.
            let source = AVURLAsset(url: media)
            let composition = AVMutableComposition()
            let range = CMTimeRange(start: .zero, duration: CMTime(seconds: 1, preferredTimescale: 600))
            let seconds = try #require(Int(env["SUITE"] == "video" ? env["VIDEO_SECONDS"] ?? "6" : "6"))
            for index in 0..<seconds {
                try await composition.insertTimeRange(range, of: source, at: CMTime(value: Int64(index), timescale: 1))
            }
            url = directory.appending(path: "source.mov")
            let writer = try #require(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality))
            let size = try #require([480: CGSize(width: 854, height: 480), 720: CGSize(width: 1280, height: 720),
                                     1080: CGSize(width: 1920, height: 1080)][Int(env["HEIGHT"]!)!])
            let context = CIContext(options: [.cacheIntermediates: false])
            let video = try await AVVideoComposition(applyingFiltersTo: composition) { request in
                let frame = targetFrame(seconds: request.compositionTime.seconds)
                    .transformed(by: CGAffineTransform(scaleX: size.width / 1920, y: size.height / 1080))
                return AVCIImageFilteringResult(resultImage: frame, ciContext: context)
            }
            writer.videoComposition = AVVideoComposition(configuration: .init(
                customVideoCompositorClass: video.customVideoCompositorClass,
                frameDuration: CMTime(value: 1, timescale: 30), instructions: video.instructions,
                renderSize: size, sourceTrackIDForFrameTiming: kCMPersistentTrackID_Invalid))
            try await writer.export(to: url, as: .mov)
        } else { url = media }
        let inspection = try await MediaInspector.shared.inspect(url)
        let identity = try inspection.identity(audioTrackID: #require(inspection.audioTracks.first).id)
        let store = LocalMediaStore(directory: directory.appending(path: "access"))
        let stepMs: Int64 = identity.durationMilliseconds <= 10_000 ? 500 : 2_000
        let cueCount = max(1, min(1_000, Int(identity.durationMilliseconds / stepMs)))
        let cues = try (0..<cueCount).map { i -> SubtitleCue in
            let s = Int64(i) * stepMs
            let e = min(identity.durationMilliseconds, s + max(100, stepMs - 50))
            return try SubtitleCue(id: UUID(), startMilliseconds: s, endMilliseconds: e,
                                   sourceText: "Voxline · 字幕 \(i + 1)")
        }
        let item = TaskMediaItem(title: "Benchmark", kind: .video, source: .associated(identity), cues: cues)
        try await store.save(mediaID: item.id, identity: identity, url: url)
        return (item, store)
    }

    func video() async throws {
        let (item, store) = try await videoFixture()
        let codec = try #require(BurnInCodec(rawValue: env["CODEC"] ?? "h264"))
        let source = try #require(item.media)
        let time = min(500, source.durationMilliseconds / 2)
        var modes = ["baseline", "core2x", "core2xEmbed", "burnIn"]
        if env["APPLE"] == "1" { modes += ["video4x", "video4xEmbed", "video4xBurn", "image4x"] }
        if env["INTERPOLATE"] == "1" {
            modes.append("fps60")
            if env["APPLE"] == "1" { modes.append("video4x60") }
        }
        if let mode = env["VIDEO_MODE"] {
            try #require(modes.contains(mode), "Mode unavailable. Check APPLE and INTERPOLATE. Available: \(modes)")
            modes = [mode]
        } else {
            let subtitles = directory.appending(path: "subtitles.mp4")
            try await measureIO("remux") {
                try await SubtitleEmbeddingExporter.export(item: item, kind: .source, to: subtitles, mediaStore: store)
            }
        }
        let referenceGenerator: AVAssetImageGenerator? = env["REFERENCE"].map { path in
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: URL(filePath: path)))
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            return generator
        }
        let referenceContext = CIContext()
        func referenceImage(at cmTime: CMTime) async throws -> CGImage? {
            if let referenceGenerator {
                return try await referenceGenerator.image(at: cmTime).image
            } else if env["MEDIA"] == nil {
                let pattern = targetFrame(seconds: cmTime.seconds)
                return referenceContext.createCGImage(pattern, from: pattern.extent)
            }
            return nil
        }
        let previewReference = try await referenceImage(at: CMTime(value: time, timescale: 1000))
        for mode in modes {
            let embedded = mode.hasSuffix("Embed")
            let burned = mode == "burnIn" || mode.hasSuffix("Burn")
            var options = BurnInOptions()
            options.kind = .source
            options.codec = codec
            if mode != "burnIn" {
                var enhancement = BurnInOptions.EnhancedVideo()
                var settings = VideoEnhancement()
                if mode == "baseline" || mode == "fps60" {
                    settings.scale = 1
                    settings.noiseReduction = 0
                    settings.sharpness = 0
                    settings.contrast = 1
                } else if mode != "core2x" && mode != "core2xEmbed" {
                    settings.engine = .apple
                    settings.scale = 4
                    settings.appleImageMode = mode == "image4x"
                }
                settings.interpolate = mode.hasSuffix("60")
                enhancement.settings = settings
                enhancement.subtitles = embedded ? .embedded : burned ? .burnedIn : .none
                options.enhancement = enhancement
            }
            let plan = try await measure(mode + ".plan") {
                try await SubtitleBurnInExporter.composition(for: item, options: options, mediaStore: store)
            }
            defer { plan.releaseAccess() }
            values[mode + ".width"] = plan.renderSize.width
            values[mode + ".height"] = plan.renderSize.height
            let image = try await measure(mode + ".preview.first") { try await plan.preview(atMilliseconds: time) }
            _ = try await measure(mode + ".preview.next") { try await plan.preview(atMilliseconds: time / 2) }
            let scoresQuality = !burned
            if let previewReference, scoresQuality {
                let metrics = try compareLuma(image, reference: previewReference)
                values[mode + ".SSIM"] = metrics.ssim
                values[mode + ".RMSE"] = metrics.rmse
                if let psnr = metrics.psnr { values[mode + ".PSNR.dB"] = psnr }
                else { notes[mode + ".PSNR.dB"] = "∞" }
            }
            let trial = directory.appending(path: mode + ".mp4")
            try await measureIO(mode + ".trial") {
                try await SubtitleBurnInExporter.export(plan, to: trial, codec: codec, quality: .original, sampleStart: 0) { _ in }
            }
            let seconds = min(5, plan.duration.seconds)
            let asset = AVURLAsset(url: trial)
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            if embedded {
                try #require(try await asset.loadTracks(withMediaType: .subtitle).count == 1)
            }
            let cursor = try #require(track.makeSampleCursorAtFirstSampleInDecodeOrder())
            var frames = 1
            while cursor.stepInDecodeOrder(byCount: 1) == 1 { frames += 1 }
            let ms = values[mode + ".trial.ms"]!
            values[mode + ".fps"] = 1000 * Double(frames) / ms
            values[mode + ".trial.MiB"] = Double(try #require(trial.resourceValues(forKeys: [.fileSizeKey]).fileSize)) / 1048576
            values[mode + ".estimate.ms"] = ms * plan.duration.seconds / seconds
            if scoresQuality && (referenceGenerator != nil || env["MEDIA"] == nil) {
                let candidateTimes = [0.5, 2.0, 3.5].filter { $0 < seconds - 0.25 }
                let sampleTimes = candidateTimes.isEmpty ? [Double(time) / 1000] : candidateTimes
                let exportedGenerator = AVAssetImageGenerator(asset: asset)
                exportedGenerator.appliesPreferredTrackTransform = true
                exportedGenerator.requestedTimeToleranceBefore = .zero
                exportedGenerator.requestedTimeToleranceAfter = .zero
                var ssimSum = 0.0, rmseSum = 0.0, psnrValues = [Double]()
                for t in sampleTimes {
                    let result = try await exportedGenerator.image(at: CMTime(seconds: t, preferredTimescale: 600))
                    guard let ref = try await referenceImage(at: result.actualTime) else { continue }
                    let m = try compareLuma(result.image, reference: ref)
                    ssimSum += m.ssim
                    rmseSum += m.rmse
                    if let psnr = m.psnr { psnrValues.append(psnr) }
                }
                values[mode + ".export.SSIM"] = ssimSum / Double(sampleTimes.count)
                values[mode + ".export.RMSE"] = rmseSum / Double(sampleTimes.count)
                if psnrValues.count == sampleTimes.count {
                    values[mode + ".export.PSNR.dB"] = psnrValues.reduce(0, +) / Double(psnrValues.count)
                } else {
                    notes[mode + ".export.PSNR.dB"] = "∞"
                }
            }
            if env["FULL"] == "1" {
                let full = directory.appending(path: mode + "-full.mp4")
                var remuxStart: ContinuousClock.Instant?
                try await measureIO(mode + ".full") {
                    try await SubtitleBurnInExporter.export(plan, to: full, codec: codec, quality: .original) { progress in
                        if remuxStart == nil && plan.encodingFraction(at: progress) == nil { remuxStart = .now }
                    }
                }
                let movie = AVURLAsset(url: full)
                if embedded {
                    let start = try #require(remuxStart)
                    values[mode + ".full.remux.ms"] = start.duration(to: .now).milliseconds
                    try #require(try await movie.loadTracks(withMediaType: .subtitle).count == 1)
                }
                let duration = try await movie.load(.duration).seconds
                try #require(abs(duration - plan.duration.seconds) < 0.5)
                values[mode + ".full.speed"] = 1000 * duration / values[mode + ".full.ms"]!
                values[mode + ".full.MiB"] = Double(try #require(full.resourceValues(forKeys: [.fileSizeKey]).fileSize)) / 1048576
                values[mode + ".estimateError.pct"] = 100 * (values[mode + ".estimate.ms"]! / values[mode + ".full.ms"]! - 1)
                try FileManager.default.removeItem(at: full)
            }
            try FileManager.default.removeItem(at: trial)
        }
    }

    // Compare aligned SDR frames at the reference resolution. Use non-overlapping 8x8 luma windows.
    private func compareLuma(_ image: CGImage, reference: CGImage) throws -> (ssim: Double, rmse: Double, psnr: Double?) {
        let w = reference.width, h = reference.height
        try #require(w >= 8 && h >= 8 && abs(Double(image.width) / Double(image.height) - Double(w) / Double(h)) < 0.01)
        func gray(_ source: CGImage) throws -> [UInt8] {
            var pixels = [UInt8](repeating: 0, count: w * h)
            try pixels.withUnsafeMutableBytes { bytes in
                let context = try #require(CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
                context.interpolationQuality = .high
                context.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            return pixels
        }
        let a = try gray(image), b = try gray(reference)
        var error = 0.0, similarity = 0.0
        for y in stride(from: 0, through: h - 8, by: 8) {
            for x in stride(from: 0, through: w - 8, by: 8) {
                var u = 0.0, v = 0.0, uu = 0.0, vv = 0.0, uv = 0.0
                for row in y..<(y + 8) {
                    for i in (row * w + x)..<(row * w + x + 8) {
                        let p = Double(a[i]), q = Double(b[i])
                        error += (p - q) * (p - q)
                        u += p; v += q; uu += p * p; vv += q * q; uv += p * q
                    }
                }
                u /= 64; v /= 64
                let luminance = (2*u*v + 6.5025) / (u*u + v*v + 6.5025)
                similarity += luminance * (2 * (uv/64 - u*v) + 58.5225) / ((uu + vv)/64 - u*u - v*v + 58.5225)
            }
        }
        let blocks = Double((w / 8) * (h / 8))
        let ssim = similarity / blocks
        let rmse = sqrt(error / (blocks * 64))
        let psnr = error > 0 ? 10 * log10(255 * 255 * blocks * 64 / error) : nil
        return (ssim, rmse, psnr)
    }
}
