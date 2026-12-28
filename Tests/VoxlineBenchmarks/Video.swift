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
            for index in 0..<6 {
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
        let cue = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: min(1500, identity.durationMilliseconds),
                                  sourceText: "Voxline · 字幕")
        let item = TaskMediaItem(title: "Benchmark", kind: .video, source: .associated(identity), cues: [cue])
        try await store.save(mediaID: item.id, identity: identity, url: url)
        return (item, store)
    }

    func video() async throws {
        let (item, store) = try await videoFixture()
        let source = try #require(item.media)
        let time = min(500, source.durationMilliseconds / 2)
        let subtitles = directory.appending(path: "subtitles.mp4")
        try await measure("remux") {
            try await SubtitleEmbeddingExporter.export(item: item, kind: .source, to: subtitles, mediaStore: store)
        }
        var modes = ["baseline", "core2x", "burnIn"]
        if env["APPLE"] == "1" { modes += ["video4x", "image4x"] }
        if env["INTERPOLATE"] == "1" {
            modes.append("fps60")
            if env["APPLE"] == "1" { modes.append("video4x60") }
        }
        let reference: CGImage?
        if let path = env["REFERENCE"] {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: URL(filePath: path)))
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            reference = try await generator.image(at: CMTime(value: time, timescale: 1000)).image
        } else if env["MEDIA"] == nil {
            let pattern = targetFrame(seconds: Double(time) / 1000)
            reference = CIContext().createCGImage(pattern, from: pattern.extent)
        } else {
            reference = nil
        }
        for mode in modes {
            var options = BurnInOptions()
            options.kind = .source
            if mode != "burnIn" {
                var enhancement = BurnInOptions.EnhancedVideo()
                var settings = VideoEnhancement()
                if mode == "baseline" || mode == "fps60" {
                    settings.scale = 1
                    settings.noiseReduction = 0
                    settings.sharpness = 0
                    settings.contrast = 1
                } else if mode != "core2x" {
                    settings.engine = .apple
                    settings.scale = 4
                    settings.appleImageMode = mode == "image4x"
                }
                settings.interpolate = mode.hasSuffix("60")
                enhancement.settings = settings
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
            if let reference, mode != "burnIn" {
                try compareLuma(image, reference: reference, label: mode)
            }
            let trial = directory.appending(path: mode + ".mp4")
            try await measure(mode + ".trial") {
                try await SubtitleBurnInExporter.export(plan, to: trial, codec: .h264, quality: .original, sampleStart: 0) { _ in }
            }
            let seconds = min(5, plan.duration.seconds)
            let asset = AVURLAsset(url: trial)
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let cursor = try #require(track.makeSampleCursorAtFirstSampleInDecodeOrder())
            var frames = 1
            while cursor.stepInDecodeOrder(byCount: 1) == 1 { frames += 1 }
            let ms = values[mode + ".trial.ms"]!
            values[mode + ".fps"] = 1000 * Double(frames) / ms
            values[mode + ".trial.MiB"] = Double(try #require(trial.resourceValues(forKeys: [.fileSizeKey]).fileSize)) / 1048576
            values[mode + ".estimate.ms"] = ms * plan.duration.seconds / seconds
            if env["FULL"] == "1" {
                let full = directory.appending(path: mode + "-full.mp4")
                try await measure(mode + ".full") {
                    try await SubtitleBurnInExporter.export(plan, to: full, codec: .h264, quality: .original) { _ in }
                }
                values[mode + ".estimateError.pct"] = 100 * (values[mode + ".estimate.ms"]! / values[mode + ".full.ms"]! - 1)
                try FileManager.default.removeItem(at: full)
            }
            try FileManager.default.removeItem(at: trial)
        }
    }

    // Compare aligned SDR frames at the reference resolution. Use non-overlapping 8x8 luma windows.
    private func compareLuma(_ image: CGImage, reference: CGImage, label: String) throws {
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
        values[label + ".SSIM"] = similarity / blocks
        values[label + ".RMSE"] = sqrt(error / (blocks * 64))
        if error > 0 { values[label + ".PSNR.dB"] = 10 * log10(255 * 255 * blocks * 64 / error) }
        else { notes[label + ".PSNR.dB"] = "∞" }
    }
}
