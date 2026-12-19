import AVFoundation
import Foundation
import VoxlineCore

public enum TranscriptionAudioUpload {
    /// Transport-only silence preserves the source range and original PCM file.
    public static func paddedToOneSecond(_ audio: TranscriptionAudio) throws -> Data {
        try pcm16(audio, padToSecond: true)
    }

    public static func pcm16(_ audio: TranscriptionAudio, padToSecond: Bool = false) throws -> Data {
        try Task.checkCancellation()
        let file = try AVAudioFile(forReading: audio.localURL, commonFormat: .pcmFormatInt16, interleaved: true)
        guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
              file.length > 0, file.length <= 120 * 16_000, !padToSecond || file.length < 16_000, (file.length + 15) / 16 == audio.durationMilliseconds,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw TranscriptionInputError.invalidAudio
        }
        try file.read(into: buffer)
        guard Int64(buffer.frameLength) == file.length, let samples = buffer.int16ChannelData?[0] else {
            throw TranscriptionInputError.invalidAudio
        }
        try Task.checkCancellation()
        let byteCount = Int(file.length) * 2
        let payloadSize = padToSecond ? 32_000 : byteCount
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
        if padToSecond { data.append(Data(count: payloadSize - byteCount)) }
        return data
    }

}
