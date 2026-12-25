import Accelerate
import Foundation

/// Multi-feature speech-band VAD and pause-boundary finder for 16 kHz mono Float32 PCM.
public enum SpeechActivityDetector {
    public static let sampleRate = 16_000
    static let frameSamples = 320 // 20 ms
    private static let fftLength = 512
    private static let log2FFTLength: vDSP_Length = 9
    // At 16 kHz / 512 bins (31.25 Hz per bin): speech band 312–3406 Hz = bins 10...109.
    private static let speechLowBin = 10
    private static let speechHighBin = 109
    private static let fullLowBin = 2
    private static let fullHighBin = 250

    struct FrameMetrics {
        let rms: Float
        let speechBandRatio: Float
        let spectralFlatness: Float
    }

    /// Returns a 16-frame-aligned split offset inside `samples` that avoids cutting mid-speech.
    /// When the tail already ends in silence or has flat constant energy, returns `samples.count`.
    public static func findBestSplitFrame(in samples: UnsafeBufferPointer<Float>) -> Int {
        guard samples.count >= sampleRate else { return samples.count }
        let frames = analyzeFrames(samples)
        guard frames.count >= 25 else { return samples.count }
        let active = activeFlags(for: frames)

        // If the trailing 300 ms (15 frames) is already inactive, the target boundary sits inside silence.
        let trailingFrames = min(15, active.count)
        if active.suffix(trailingFrames).allSatisfy({ !$0 }) {
            return samples.count
        }

        // Prefer the latest clear silence run (>= 200 ms), falling back to >= 120 ms.
        var runs: [Range<Int>] = []
        var runStart: Int?
        for (index, isActive) in active.enumerated() {
            if !isActive {
                if runStart == nil { runStart = index }
            } else if let start = runStart {
                runs.append(start..<index)
                runStart = nil
            }
        }
        if let start = runStart { runs.append(start..<active.count) }

        if let preferred = runs.last(where: { $0.count >= 10 }) ?? runs.last(where: { $0.count >= 6 }) {
            let midFrame = (preferred.lowerBound + preferred.upperBound) / 2
            let sampleOffset = alignedSampleOffset(midFrame * frameSamples, upperBound: samples.count)
            if sampleOffset > 0, sampleOffset < samples.count { return sampleOffset }
        }

        // No clear silence run: search for an energy valley (100 ms moving average) relative to active speech.
        let activeRMS = zip(frames, active).compactMap { $1 ? $0.rms : nil }.sorted()
        guard !activeRMS.isEmpty else { return samples.count }
        let medianActive = activeRMS[activeRMS.count / 2]
        guard medianActive > 0.005 else { return samples.count }

        let window = 5 // 100 ms
        guard frames.count > window * 2 else { return samples.count }
        var bestIndex: Int?
        var bestMean = Float.infinity
        var rollingSum: Float = 0
        for index in 0..<frames.count {
            rollingSum += frames[index].rms
            if index >= window { rollingSum -= frames[index - window].rms }
            if index >= window - 1 {
                let mean = rollingSum / Float(window)
                if mean < bestMean {
                    bestMean = mean
                    bestIndex = index - window / 2
                }
            }
        }
        if let bestIndex, bestMean < medianActive * 0.35 {
            let sampleOffset = alignedSampleOffset(bestIndex * frameSamples, upperBound: samples.count)
            if sampleOffset > 0, sampleOffset < samples.count { return sampleOffset }
        }
        return samples.count
    }

    /// Detects speech segments padded by 200 ms with adaptive noise floor, music/noise rejection,
    /// non-silent fallback, and pause-aware splitting bounded by `maxSegmentFrames`.
    public static func speechRanges(in samples: [Float], maxSegmentFrames: Int) -> [Range<Int>] {
        guard !samples.isEmpty, maxSegmentFrames >= sampleRate else { return [] }
        return samples.withUnsafeBufferPointer { buffer in
            var peak: Float = 0
            vDSP_maxmgv(buffer.baseAddress!, 1, &peak, vDSP_Length(buffer.count))
            // True digital or near-digital silence makes no paid API request.
            guard peak > 0.008 else { return [] }

            let frames = analyzeFrames(buffer)
            var active = activeFlags(for: frames)
            var ranges = mergedRanges(from: active, sampleCount: buffer.count)

            // Speaker-playback or distant-mic fallback when spectral VAD filters everything out.
            if ranges.isEmpty {
                let fallbackThreshold = max(Float(0.004), peak * 0.12)
                active = frames.map { $0.rms > fallbackThreshold }
                ranges = mergedRanges(from: active, sampleCount: buffer.count)
            }
            if ranges.isEmpty {
                ranges = [0..<buffer.count]
            }

            var bounded: [Range<Int>] = []
            for range in ranges {
                var cursor = range.lowerBound
                while cursor < range.upperBound {
                    let remaining = range.upperBound - cursor
                    if remaining <= maxSegmentFrames {
                        bounded.append(cursor..<range.upperBound)
                        break
                    }
                    let minProgress = max(sampleRate, maxSegmentFrames / 2)
                    let searchStart = cursor + minProgress
                    let searchEnd = cursor + maxSegmentFrames
                    let tailSlice = UnsafeBufferPointer(rebasing: buffer[searchStart..<searchEnd])
                    let splitInTail = findBestSplitFrame(in: tailSlice)
                    let split = alignedSampleOffset(searchStart + splitInTail, upperBound: searchEnd)
                    let resolvedEnd = split > cursor ? split : searchEnd
                    bounded.append(cursor..<resolvedEnd)
                    cursor = resolvedEnd
                }
            }
            return bounded
        }
    }

    static func analyzeFrames(_ samples: UnsafeBufferPointer<Float>) -> [FrameMetrics] {
        let count = samples.count / frameSamples
        guard count > 0, let base = samples.baseAddress,
              let setup = vDSP_create_fftsetup(log2FFTLength, FFTRadix(kFFTRadix2)) else {
            return []
        }
        defer { vDSP_destroy_fftsetup(setup) }

        var hann = [Float](repeating: 0, count: frameSamples)
        vDSP_hann_window(&hann, vDSP_Length(frameSamples), Int32(vDSP_HANN_NORM))

        let halfFFT = fftLength / 2
        var windowed = [Float](repeating: 0, count: fftLength)
        var real = [Float](repeating: 0, count: halfFFT)
        var imag = [Float](repeating: 0, count: halfFFT)
        var magnitudes = [Float](repeating: 0, count: halfFFT)

        var results: [FrameMetrics] = []
        results.reserveCapacity(count)

        for frameIndex in 0..<count {
            let framePtr = base.advanced(by: frameIndex * frameSamples)
            var rms: Float = 0
            vDSP_rmsqv(framePtr, 1, &rms, vDSP_Length(frameSamples))

            // Remove DC offset before spectral analysis so DC signals do not corrupt flatness/ratio.
            var mean: Float = 0
            vDSP_meanv(framePtr, 1, &mean, vDSP_Length(frameSamples))
            var negMean = -mean
            vDSP_vsadd(framePtr, 1, &negMean, &windowed, 1, vDSP_Length(frameSamples))
            vDSP_vmul(windowed, 1, hann, 1, &windowed, 1, vDSP_Length(frameSamples))
            for idx in frameSamples..<fftLength { windowed[idx] = 0 }

            real.withUnsafeMutableBufferPointer { realBuf in
                imag.withUnsafeMutableBufferPointer { imagBuf in
                    var split = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                    windowed.withUnsafeBytes { raw in
                        let pairs = raw.bindMemory(to: DSPComplex.self)
                        vDSP_ctoz(pairs.baseAddress!, 2, &split, 1, vDSP_Length(halfFFT))
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2FFTLength, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(halfFFT))
                }
            }

            var speechPower: Float = 0
            var fullPower: Float = 0
            var logSum: Float = 0
            let speechBins = speechHighBin - speechLowBin + 1
            for bin in fullLowBin...fullHighBin {
                let power = magnitudes[bin]
                fullPower += power
                if bin >= speechLowBin && bin <= speechHighBin {
                    speechPower += power
                    logSum += logf(max(power, 1e-12))
                }
            }
            let ratio = fullPower > 1e-10 ? speechPower / fullPower : 0
            let meanSpeech = speechPower / Float(speechBins)
            let flatness = meanSpeech > 1e-10 ? expf(logSum / Float(speechBins)) / meanSpeech : 1
            results.append(FrameMetrics(rms: rms, speechBandRatio: ratio, spectralFlatness: flatness))
        }
        return results
    }

    private static func activeFlags(for frames: [FrameMetrics]) -> [Bool] {
        guard !frames.isEmpty else { return [] }
        let sortedRMS = frames.map(\.rms).sorted()
        let p2 = sortedRMS[min(sortedRMS.count - 1, frames.count * 2 / 100)]
        let noiseFloor = min(max(p2, 0.003), 0.025)

        var flags = frames.map { frame -> Bool in
            let aboveFloor = frame.rms > max(0.008, noiseFloor * 2.2)
            let speechSpectral = frame.speechBandRatio >= 0.45 || frame.rms > max(0.02, noiseFloor * 3.5)
            let nonNoiseShape = frame.spectralFlatness < 0.72 || frame.rms > max(0.05, noiseFloor * 5.0)
            return aboveFloor && speechSpectral && nonNoiseShape
        }

        // Suppress isolated clicks shorter than 60 ms (3 frames) unless peak is strongly loud.
        var idx = 0
        while idx < flags.count {
            guard flags[idx] else { idx += 1; continue }
            var end = idx
            var maxRMS: Float = 0
            while end < flags.count && flags[end] {
                maxRMS = max(maxRMS, frames[end].rms)
                end += 1
            }
            if end - idx < 3 && maxRMS < 0.05 {
                for clear in idx..<end { flags[clear] = false }
            }
            idx = end
        }
        return flags
    }

    private static func mergedRanges(from active: [Bool], sampleCount: Int) -> [Range<Int>] {
        let padding = 3200 // 200 ms before & after (merges pauses <= 400 ms)
        var ranges: [Range<Int>] = []
        var idx = 0
        while idx < active.count {
            guard active[idx] else { idx += 1; continue }
            var end = idx
            while end < active.count && active[end] { end += 1 }
            let startSample = alignedSampleOffset(max(0, idx * frameSamples - padding), upperBound: sampleCount)
            let endSample = alignedSampleOffset(min(sampleCount, end * frameSamples + padding), upperBound: sampleCount)
            if let last = ranges.last, startSample <= last.upperBound {
                ranges[ranges.count - 1] = last.lowerBound..<max(last.upperBound, endSample)
            } else if endSample > startSample {
                ranges.append(startSample..<endSample)
            }
            idx = end
        }
        return ranges
    }

    private static func alignedSampleOffset(_ offset: Int, upperBound: Int) -> Int {
        let clamped = min(max(0, offset), upperBound)
        let aligned = clamped - (clamped % 16)
        return aligned == 0 && clamped > 0 ? clamped : aligned
    }
}
