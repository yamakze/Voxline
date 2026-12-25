import AVFoundation
import Foundation
import VoxlineCore

/// Segments bounded 16 kHz PCM into pause-aligned speech chunks for audio-chat and native cloud ASR protocols.
public enum SpeechAudioChunker {
    public static func chunks(from audio: TranscriptionAudio,
                              maxChunkMilliseconds: Int64 = CloudTranscriptionProtocol.maxSpeechChunkMilliseconds) throws -> [TranscriptionAudio] {
        try Task.checkCancellation()
        guard maxChunkMilliseconds >= 1_000, maxChunkMilliseconds <= 120_000 else {
            throw AudioExtractionError.invalidPCM
        }
        let source = try AVAudioFile(forReading: audio.localURL)
        guard source.processingFormat.sampleRate == 16_000, source.processingFormat.channelCount == 1,
              source.length > 0, source.length <= 120 * 16_000,
              (source.length + 15) / 16 == audio.durationMilliseconds,
              let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: AVAudioFrameCount(source.length)) else {
            throw AudioExtractionError.invalidPCM
        }
        try source.read(into: buffer)
        guard let samples = buffer.floatChannelData?[0] else { throw AudioExtractionError.invalidPCM }
        let waveform = Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
        guard waveform.allSatisfy(\.isFinite) else { throw AudioExtractionError.invalidPCM }

        let maxSliceFrames = Int(maxChunkMilliseconds) * 16
        let ranges = SpeechActivityDetector.speechRanges(in: waveform, maxSegmentFrames: maxSliceFrames)
        if ranges.isEmpty {
            // A silence-only extraction still has a checkpoint; it makes no paid request.
            return [try TranscriptionAudio(localURL: audio.localURL, sourceStartMilliseconds: audio.sourceStartMilliseconds,
                durationMilliseconds: audio.durationMilliseconds, isSilent: true)]
        }

        let directory = audio.localURL.deletingLastPathComponent().appendingPathComponent("speech", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let reusableSlice = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: AVAudioFrameCount(maxSliceFrames)),
              let reusableDestination = reusableSlice.floatChannelData?[0] else { throw AudioExtractionError.invalidPCM }
        let pcm16Settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]

        var result: [TranscriptionAudio] = []
        result.reserveCapacity(ranges.count)
        for range in ranges {
            try Task.checkCancellation()
            let start = range.lowerBound
            let end = range.upperBound
            let url = directory.appendingPathComponent("\(audio.localURL.deletingPathExtension().lastPathComponent)-\(start)-\(end).wav")
            if FileManager.default.fileExists(atPath: url.path) {
                let cached = try AVAudioFile(forReading: url)
                guard cached.length == end - start, cached.fileFormat.sampleRate == 16_000,
                      cached.fileFormat.channelCount == 1, cached.fileFormat.commonFormat == .pcmFormatInt16 else {
                    throw AudioExtractionError.invalidPCM
                }
            } else {
                let count = end - start
                reusableSlice.frameLength = AVAudioFrameCount(count)
                reusableDestination.update(from: samples.advanced(by: start), count: count)
                let temporary = directory.appendingPathComponent("\(UUID()).partial.wav")
                do {
                    do {
                        let writer = try AVAudioFile(forWriting: temporary, settings: pcm16Settings)
                        try writer.write(from: reusableSlice)
                    }
                    try Task.checkCancellation()
                    try FileManager.default.moveItem(at: temporary, to: url)
                } catch {
                    let cause = error
                    if FileManager.default.fileExists(atPath: temporary.path) { try FileManager.default.removeItem(at: temporary) }
                    throw cause
                }
            }
            let sourceStart = audio.sourceStartMilliseconds + Int64(start / 16)
            let sourceEnd = audio.sourceStartMilliseconds + Int64((end + 15) / 16)
            result.append(try .init(localURL: url, sourceStartMilliseconds: sourceStart,
                durationMilliseconds: sourceEnd - sourceStart))
        }
        return result
    }
}
