import AVFoundation
import Foundation
import Testing
import VoxlineCore
import VoxlineMedia

@Suite("Silence trimming, pause-aware extraction, and lossless FLAC upload")
struct SpeechActivityDetectorTests {
    /// Generates harmonic voice-like energy in the 312–3406 Hz speech band.
    private static func speechSample(at sampleIndex: Int, amplitude: Float = 0.25) -> Float {
        let t = Float(sampleIndex) / 16_000.0
        let f1 = sinf(2 * .pi * 440 * t)
        let f2 = 0.6 * sinf(2 * .pi * 920 * t)
        let f3 = 0.4 * sinf(2 * .pi * 1650 * t)
        return amplitude * (f1 + f2 + f3) / 2.0
    }

    @Test func speechChunksPreserveQuietSpeechRejectSilenceAndSplitAtPauses() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("speech.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let totalSeconds = 26
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(16_000 * totalSeconds)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData?[0])
        // Segment A: 1..2s; Pause: 2..4s; Continuous Segment B: 4..26s with a 0.3s internal pause at 16.0..16.3s
        // (merged by 200ms padding so sub-splitting must locate the 16.0..16.3s pause instead of hard cutting at 23.8s).
        for index in 0..<Int(buffer.frameLength) {
            let second = Double(index) / 16_000.0
            let speaking = (second >= 1.0 && second < 2.0)
                || (second >= 4.0 && second < 16.0)
                || (second >= 16.3 && second < 25.5)
            samples[index] = speaking ? Self.speechSample(at: index, amplitude: second < 2 ? 0.002 : 0.25) : 0
        }
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        let input = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 100_000,
                                           durationMilliseconds: Int64(totalSeconds * 1_000))
        let chunks = try SpeechAudioChunker.chunks(from: input, maxChunkMilliseconds: 20_000)
        // Segment A (0.8..2.2s) + Segment B sub-split cleanly inside the 16.0..16.3s pause.
        #expect(chunks.count == 3)
        #expect(chunks[0].sourceStartMilliseconds == 100_800)
        #expect(chunks[0].durationMilliseconds == 1_400)
        #expect(chunks.allSatisfy { $0.durationMilliseconds <= 20_000 })
        let splitMs = chunks[1].sourceStartMilliseconds + chunks[1].durationMilliseconds - 100_000
        #expect(splitMs >= 15_900 && splitMs <= 16_400)
        #expect(chunks[2].sourceStartMilliseconds == chunks[1].sourceStartMilliseconds + chunks[1].durationMilliseconds)

        let file = try AVAudioFile(forReading: chunks[0].localURL)
        #expect(file.fileFormat.commonFormat == .pcmFormatInt16)
        #expect(file.length == 1_400 * 16)
        #expect(try SpeechAudioChunker.chunks(from: input, maxChunkMilliseconds: 20_000).map(\.localURL) == chunks.map(\.localURL))

        // Pure silence produces a single silent placeholder chunk.
        for index in 0..<Int(buffer.frameLength) { samples[index] = 0 }
        let silentURL = directory.appendingPathComponent("silent.wav")
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: silentURL, settings: format.settings)
            try file.write(from: buffer)
        }
        let silent = try SpeechAudioChunker.chunks(from: .init(localURL: silentURL, sourceStartMilliseconds: 100_000,
                                                               durationMilliseconds: Int64(totalSeconds * 1_000)))
        #expect(silent.count == 1 && silent[0].isSilent)
    }

    @Test func findBestSplitFramePreservesSilentOrFlatTailsAndPullsBackMidSpeech() {
        // 1) Trailing silence -> stays at full boundary.
        var trailingSilent = [Float](repeating: 0, count: 16_000 * 5)
        for i in 0..<(16_000 * 4) { trailingSilent[i] = Self.speechSample(at: i) }
        let silentSplit = trailingSilent.withUnsafeBufferPointer { SpeechActivityDetector.findBestSplitFrame(in: $0) }
        #expect(silentSplit == trailingSilent.count)

        // 2) Flat constant energy -> stays at full boundary.
        let flat = [Float](repeating: 0.25, count: 16_000 * 5)
        let flatSplit = flat.withUnsafeBufferPointer { SpeechActivityDetector.findBestSplitFrame(in: $0) }
        #expect(flatSplit == flat.count)

        // 3) Active speech across boundary with a 0.6s pause at 3.0..3.6s -> pulls back into pause, 16-frame aligned.
        var midSpeech = [Float](repeating: 0, count: 16_000 * 5)
        for i in 0..<midSpeech.count {
            let second = Double(i) / 16_000.0
            midSpeech[i] = (second < 3.0 || second >= 3.6) ? Self.speechSample(at: i) : 0
        }
        let pulled = midSpeech.withUnsafeBufferPointer { SpeechActivityDetector.findBestSplitFrame(in: $0) }
        #expect(pulled % 16 == 0)
        #expect(pulled >= Int(3.0 * 16_000) && pulled <= Int(3.6 * 16_000))
    }

    @Test func audioExtractorSplitsAtPauseBoundaryWithZeroFrameLoss() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("pause-boundary.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let totalSeconds = 125
        let chunkFrames = 16_000
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)))
        buffer.frameLength = AVAudioFrameCount(chunkFrames)
        let samples = try #require(buffer.floatChannelData?[0])
        // Speech across the 120s mark (115..125s), with a clean 1.0s silence valley at 114..115s.
        try autoreleasepool {
            let writer = try AVAudioFile(forWriting: url, settings: format.settings)
            for second in 0..<totalSeconds {
                let isPause = (second == 114)
                for i in 0..<chunkFrames {
                    samples[i] = isPause ? 0 : Self.speechSample(at: second * chunkFrames + i)
                }
                try writer.write(from: buffer)
            }
        }
        let identity = try await MediaInspector.shared.inspect(url).identity(audioTrackID: 1)
        let extractor = AudioExtractor(directory: directory.appendingPathComponent("cache"))
        let mediaID = UUID()
        let extracted = try await extractor.extract(mediaURL: url, mediaID: mediaID, identity: identity)
        #expect(extracted.chunks.count == 2)
        // Chunk 0 must split inside the 114..115s pause rather than cutting speech at 120s.
        #expect(extracted.chunks[0].sourceStartMilliseconds == 0)
        #expect(extracted.chunks[0].durationMilliseconds >= 114_000 && extracted.chunks[0].durationMilliseconds <= 115_000)
        #expect(extracted.chunks[1].sourceStartMilliseconds == extracted.chunks[0].durationMilliseconds)
        // Exact frame continuity across all chunks (no dropped or duplicated samples).
        var totalReadFrames: Int64 = 0
        for chunk in extracted.chunks {
            totalReadFrames += try AVAudioFile(forReading: chunk.localURL).length
        }
        #expect(totalReadFrames == Int64(totalSeconds * 16_000))
        let reused = try await extractor.extract(mediaURL: url, mediaID: mediaID, identity: identity)
        #expect(reused.reusedCache)
        #expect(reused.chunks.map(\.durationMilliseconds) == extracted.chunks.map(\.durationMilliseconds))
    }

    @Test func flacUploadIsLosslessSampleExactAndSmallerThanPCM16() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wavURL = directory.appendingPathComponent("source.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let frameCount = 16_000 * 4
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)))
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let samples = try #require(buffer.floatChannelData?[0])
        for i in 0..<frameCount {
            samples[i] = i < 16_000 ? 0 : Self.speechSample(at: i, amplitude: 0.4)
        }
        try autoreleasepool {
            let writer = try AVAudioFile(forWriting: wavURL, settings: format.settings)
            try writer.write(from: buffer)
        }
        let audio = try TranscriptionAudio(localURL: wavURL, sourceStartMilliseconds: 0, durationMilliseconds: 4_000)
        let pcm16Data = try TranscriptionAudioUpload.pcm16(audio)
        let flacData = try TranscriptionAudioUpload.flac(audio)
        #expect(flacData.prefix(4) == Data("fLaC".utf8))
        #expect(flacData.count < pcm16Data.count)

        // Decode FLAC back via AVAudioFile and verify exact frame count and 16-bit lossless accuracy.
        let flacURL = directory.appendingPathComponent("roundtrip.flac")
        try flacData.write(to: flacURL)
        let decoded = try AVAudioFile(forReading: flacURL)
        #expect(decoded.length == Int64(frameCount))
        let readBuffer = try #require(AVAudioPCMBuffer(pcmFormat: decoded.processingFormat, frameCapacity: AVAudioFrameCount(frameCount)))
        try decoded.read(into: readBuffer)
        #expect(Int(readBuffer.frameLength) == frameCount)
        let decodedSamples = try #require(readBuffer.floatChannelData?[0])
        let maxError = (0..<frameCount).reduce(Float(0)) { max($0, abs(decodedSamples[$1] - samples[$1])) }
        #expect(maxError <= 1.0 / 32_767.0 + 1e-5)
    }
}
