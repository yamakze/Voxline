import Accelerate
import Foundation

/// Pause detection guides cuts. Only digital silence can be omitted from uploads.
public enum SpeechActivityDetector {
    private static let sampleRate = 16_000
    private static let frameSamples = 320 // 20 ms

    /// Returns a 16-frame-aligned split offset inside `samples` that avoids cutting mid-speech.
    /// When the tail already ends in silence or has flat constant energy, returns `samples.count`.
    public static func findBestSplitFrame(in samples: UnsafeBufferPointer<Float>) -> Int {
        guard samples.count >= sampleRate else { return samples.count }
        let frames = stride(from: 0, to: samples.count, by: frameSamples).map { offset in
            var rms: Float = 0
            vDSP_rmsqv(samples.baseAddress!.advanced(by: offset), 1, &rms,
                       vDSP_Length(min(frameSamples, samples.count - offset)))
            return rms
        }
        let active = frames.map { $0 > 0.008 }

        // If the trailing 300 ms (15 frames) is already inactive, the target boundary sits inside silence.
        if active.suffix(15).allSatisfy({ !$0 }) {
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
        let activeRMS = frames.filter { $0 > 0.008 }.sorted()
        guard !activeRMS.isEmpty else { return samples.count }
        let medianActive = activeRMS[activeRMS.count / 2]

        let window = 5 // 100 ms
        var bestIndex: Int?
        var bestMean = Float.infinity
        var rollingSum: Float = 0
        for index in 0..<frames.count {
            rollingSum += frames[index]
            if index >= window { rollingSum -= frames[index - window] }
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

    public static func speechRanges(in samples: [Float], maxSegmentFrames: Int) -> [Range<Int>] {
        guard !samples.isEmpty, maxSegmentFrames >= sampleRate else { return [] }
        return samples.withUnsafeBufferPointer { buffer in
            let active = stride(from: 0, to: buffer.count, by: frameSamples).map { offset in
                buffer[offset..<min(offset + frameSamples, buffer.count)].contains { $0 != 0 }
            }
            let ranges = mergedRanges(from: active, sampleCount: buffer.count)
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

    private static func mergedRanges(from active: [Bool], sampleCount: Int) -> [Range<Int>] {
        let padding = 3200 // 200 ms before & after (merges pauses <= 400 ms)
        var ranges: [Range<Int>] = []
        var idx = 0
        while idx < active.count {
            guard active[idx] else { idx += 1; continue }
            var end = idx
            while end < active.count && active[end] { end += 1 }
            let startSample = alignedSampleOffset(max(0, idx * frameSamples - padding), upperBound: sampleCount)
            let endSample = min(sampleCount, end * frameSamples + padding)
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
