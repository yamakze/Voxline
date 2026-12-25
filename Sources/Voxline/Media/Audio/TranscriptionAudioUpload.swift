import AVFoundation
import AudioToolbox
import Foundation
import VoxlineCore

public enum TranscriptionAudioUpload {
    static func openBoundedPCM(_ audio: TranscriptionAudio, commonFormat: AVAudioCommonFormat? = nil,
                               interleaved: Bool = false, invalidError: any Error = TranscriptionInputError.invalidAudio) throws -> AVAudioFile {
        let file = if let commonFormat {
            try AVAudioFile(forReading: audio.localURL, commonFormat: commonFormat, interleaved: interleaved)
        } else {
            try AVAudioFile(forReading: audio.localURL)
        }
        guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
              file.length > 0, file.length <= 120 * 16_000,
              (file.length + 15) / 16 == audio.durationMilliseconds else {
            throw invalidError
        }
        return file
    }

    /// Converts 16 kHz mono PCM into PCM16 WAV bytes; optionally pads short clips with trailing silence.
    public static func pcm16(_ audio: TranscriptionAudio, minimumDurationMilliseconds: Int64 = 0) throws -> Data {
        try Task.checkCancellation()
        let file = try openBoundedPCM(audio, commonFormat: .pcmFormatInt16, interleaved: true)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw TranscriptionInputError.invalidAudio
        }
        try file.read(into: buffer)
        guard Int64(buffer.frameLength) == file.length, let samples = buffer.int16ChannelData?[0] else {
            throw TranscriptionInputError.invalidAudio
        }
        try Task.checkCancellation()
        let byteCount = Int(file.length) * 2
        let minimumBytes = max(0, Int(minimumDurationMilliseconds)) * 32
        let payloadSize = max(byteCount, minimumBytes)
        var data = Data(capacity: 44 + payloadSize)
        data.append(contentsOf: "RIFF".utf8)
        func appendInteger<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        appendInteger(UInt32(36 + payloadSize))
        data.append(contentsOf: "WAVEfmt ".utf8)
        appendInteger(UInt32(16))
        appendInteger(UInt16(1))
        appendInteger(UInt16(1))
        appendInteger(UInt32(16_000))
        appendInteger(UInt32(32_000))
        appendInteger(UInt16(2))
        appendInteger(UInt16(16))
        data.append(contentsOf: "data".utf8)
        appendInteger(UInt32(payloadSize))
        data.append(contentsOf: UnsafeRawBufferPointer(start: samples, count: byteCount))
        if payloadSize > byteCount { data.append(Data(count: payloadSize - byteCount)) }
        return data
    }

    /// Encodes 16 kHz mono PCM as sample-exact lossless FLAC to reduce cloud upload bandwidth without priming delay.
    public static func flac(_ audio: TranscriptionAudio) throws -> Data {
        try Task.checkCancellation()
        let source = try openBoundedPCM(audio)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 16_000) else {
            throw TranscriptionInputError.invalidAudio
        }
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).flac")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let flacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatFLAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16
        ]
        try autoreleasepool {
            let writer = try AVAudioFile(forWriting: tempURL, settings: flacSettings,
                                         commonFormat: source.processingFormat.commonFormat,
                                         interleaved: source.processingFormat.isInterleaved)
            var remaining = source.length
            while remaining > 0 {
                try Task.checkCancellation()
                let requested = AVAudioFrameCount(min(remaining, Int64(buffer.frameCapacity)))
                try source.read(into: buffer, frameCount: requested)
                guard buffer.frameLength > 0 else { throw TranscriptionInputError.invalidAudio }
                try writer.write(from: buffer)
                remaining -= Int64(buffer.frameLength)
            }
        }
        try Task.checkCancellation()
        return try Data(contentsOf: tempURL)
    }
}
