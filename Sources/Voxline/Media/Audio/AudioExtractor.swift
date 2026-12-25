import AVFoundation
import AudioToolbox
import Foundation
import VoxlineCore

public enum AudioExtractionProgress: Sendable {
    case cacheInvalidated(reason: String)
    case extracting(fraction: Double)
}

public struct ExtractedAudio: Sendable {
    public let chunks: [TranscriptionAudio]
    public let reusedCache: Bool
}

/// Disk-backed PCM chunks keep both decoding and subsequent ASR inputs bounded.
public actor AudioExtractor {
    public static let directoryPath = "Voxline/Audio"
    public static let shared = AudioExtractor()
    private let directory: URL?
    private var extracting = Set<UUID>()
    private static let sampleRate: Int32 = 16_000
    private static let maximumChunkFrames: Int64 = 120 * 16_000

    public init(directory: URL? = nil) { self.directory = directory }

    public func extract(mediaURL: URL, mediaID: UUID, identity: MediaIdentity,
                        onChunk: (@Sendable (TranscriptionAudio) async throws -> Void)? = nil,
                        onProgress: @Sendable (AudioExtractionProgress) -> Void = { _ in }) async throws -> ExtractedAudio {
        try Task.checkCancellation()
        // Yielding a chunk suspends this actor while its cache is still being written.
        guard extracting.insert(mediaID).inserted else { throw AudioExtractionError.cannotDecode }
        defer { extracting.remove(mediaID) }
        let accessStarted = mediaURL.startAccessingSecurityScopedResource()
        defer { if accessStarted { mediaURL.stopAccessingSecurityScopedResource() } }
        var sourceURL = mediaURL
        sourceURL.removeAllCachedResourceValues()
        let before = try sourceURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        func checkSource() throws {
            try Task.checkCancellation()
            sourceURL.removeAllCachedResourceValues()
            let after = try sourceURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            guard before.fileSize == after.fileSize, before.contentModificationDate == after.contentModificationDate else {
                throw MediaAccessError.fileChanged
            }
        }
        let inspection = try await MediaInspector.shared.inspect(mediaURL)
        let current = try inspection.identity(audioTrackID: identity.audioTrackID)
        guard identity.matchesContent(of: current) else { throw MediaAccessError.fileChanged }
        let asset = AVURLAsset(url: mediaURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first(where: { $0.trackID == identity.audioTrackID }) else {
            throw MediaAccessError.invalidAudioTrack
        }
        let segments = try await track.load(.segments)
        guard let firstContent = segments.first(where: { !$0.isEmpty }) else { throw AudioExtractionError.emptyAudio }
        let trackRange = try await track.load(.timeRange)
        let mediaDuration = try await asset.load(.duration)
        let sourceRange = CMTimeRange(start: firstContent.timeMapping.target.start,
            end: CMTimeMinimum(trackRange.end, mediaDuration))
        guard sourceRange.isValid, sourceRange.duration > .zero else { throw AudioExtractionError.emptyAudio }
        // Decoders can return a complete final AAC packet past the requested media endpoint.
        // Only PCM frames within the native source range belong to the transcription timeline.
        let sourceEndFrame = CMTimeConvertScale(sourceRange.end, timescale: Self.sampleRate, method: .roundTowardZero).value
        try Task.checkCancellation()
        let base: URL
        if let directory { base = directory }
        else {
            base = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
                .appendingPathComponent(Self.directoryPath, isDirectory: true)
        }
        let root = base.appendingPathComponent(mediaID.uuidString, isDirectory: true)
        let manifestURL = root.appendingPathComponent("audio.json")
        let partialURL = root.appendingPathComponent("audio.partial.json")
        var records: [AudioExtractionRecord.Chunk] = []
        var expectedFrame: Int64?
        if FileManager.default.fileExists(atPath: root.path) {
            let complete = FileManager.default.fileExists(atPath: manifestURL.path)
            do {
                let record = try JSONDecoder().decode(AudioExtractionRecord.self, from: Data(contentsOf: complete ? manifestURL : partialURL))
                guard record.formatVersion == 1, record.identity.matchesContent(of: identity), !record.chunks.isEmpty else {
                    throw AudioExtractionError.invalidCache
                }
                var previousEnd: Int64 = 0
                for (index, chunk) in record.chunks.enumerated() {
                    try Task.checkCancellation()
                    let (endFrame, overflow) = chunk.sourceStartFrame.addingReportingOverflow(chunk.frameCount)
                    guard !overflow, chunk.sourceStartFrame >= previousEnd, chunk.frameCount > 0,
                          chunk.frameCount <= Self.maximumChunkFrames,
                          Double(endFrame) / 16 <= Double(identity.durationMilliseconds) + 1 else {
                        throw AudioExtractionError.invalidCache
                    }
                    let url = Self.chunkURL(in: root, index: index)
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    // A valid PCM WAV chunk must exceed the 44-byte RIFF/WAV header.
                    guard values.isRegularFile == true, let size = values.fileSize, size > 44 else {
                        throw AudioExtractionError.invalidCache
                    }
                    let file: AVAudioFile
                    do { file = try AVAudioFile(forReading: url) }
                    catch {
                        // Only explicit format failures invalidate derived PCM; other errors propagate.
                        let audioError = error as NSError
                        guard audioError.domain == NSOSStatusErrorDomain || audioError.domain == "com.apple.coreaudio.avfaudio",
                              [kAudioFileUnsupportedFileTypeError, kAudioFileUnsupportedDataFormatError,
                               kAudioFileInvalidFileError, kAudioFileInvalidChunkError, kAudioFileEndOfFileError]
                                .contains(where: { Int($0) == audioError.code }) else { throw error }
                        throw AudioExtractionError.invalidCache
                    }
                    guard file.length == chunk.frameCount, file.processingFormat.sampleRate == 16_000,
                          file.processingFormat.channelCount == 1, file.fileFormat.commonFormat == .pcmFormatFloat32 else {
                        throw AudioExtractionError.invalidCache
                    }
                    previousEnd = endFrame
                }
                try checkSource()
                records = record.chunks
                expectedFrame = previousEnd
            } catch is DecodingError {
                onProgress(.cacheInvalidated(reason: String(localized: "音频缓存记录损坏，重新提取。", bundle: voxlineLocalizationBundle)))
            } catch AudioExtractionError.invalidCache {
                onProgress(.cacheInvalidated(reason: String(localized: "音频缓存与媒体不符或不完整，重新提取。", bundle: voxlineLocalizationBundle)))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                onProgress(.cacheInvalidated(reason: String(localized: "音频缓存文件缺失，重新提取。", bundle: voxlineLocalizationBundle)))
            }
            if records.isEmpty {
                try Task.checkCancellation()
                try FileManager.default.removeItem(at: root)
            } else {
                // A consumer error is never a cache miss. Deliver only after validating the entire prefix.
                let cached = try AudioExtractionRecord(formatVersion: 1, identity: identity, chunks: records)
                    .audio(in: root, reusedCache: true)
                for chunk in cached.chunks {
                    try Task.checkCancellation()
                    try await onChunk?(chunk)
                }
                try checkSource()
                if complete {
                    onProgress(.extracting(fraction: 1))
                    return cached
                }
            }
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        let reader = try AVAssetReader(asset: asset)
        let start = expectedFrame.map { CMTime(value: $0, timescale: Self.sampleRate) } ?? sourceRange.start
        reader.timeRange = CMTimeRange(start: start, end: sourceRange.end)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw AudioExtractionError.cannotDecode }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? AudioExtractionError.cannotDecode }
        defer { if reader.status == .reading { reader.cancelReading() } }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000),
              let destination = buffer.floatChannelData?[0] else { throw AudioExtractionError.invalidPCM }
        var writer: AVAudioFile?
        var chunkStart: Int64 = 0
        var chunkFrames: Int64 = 0
        var tailSamples: [Float] = []
        // On a long stream expose one Whisper window promptly, then amortize later provider calls.
        let firstLimit: Int64 = onChunk != nil && sourceEndFrame > 2 * Self.maximumChunkFrames
            ? 30 * 16_000 : Self.maximumChunkFrames
        func chunkLimit() -> Int64 { records.isEmpty ? firstLimit : Self.maximumChunkFrames }
        func pauseSearchFrames(for limit: Int64) -> Int64 { min(limit / 3, 15 * 16_000) }
        func openWriter(at rawStart: Int64) throws {
            // Align new chunk starts to whole-millisecond boundaries (multiples of 16 frames) so ms slicing stays sample-accurate.
            let subMillisecondLead = Int(rawStart % 16)
            chunkStart = rawStart - Int64(subMillisecondLead)
            chunkFrames = 0
            writer = try AVAudioFile(forWriting: Self.chunkURL(in: root, index: records.count),
                                     settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            if subMillisecondLead > 0 {
                destination.initialize(repeating: 0, count: subMillisecondLead)
                buffer.frameLength = AVAudioFrameCount(subMillisecondLead)
                try writer?.write(from: buffer)
                chunkFrames += Int64(subMillisecondLead)
            }
        }
        func writeSlice(_ slice: ArraySlice<Float>) throws {
            var cursor = slice.startIndex
            while cursor < slice.endIndex {
                let count = min(slice.endIndex - cursor, Int(buffer.frameCapacity))
                slice[cursor..<(cursor + count)].withUnsafeBufferPointer { src in
                    destination.update(from: src.baseAddress!, count: count)
                }
                buffer.frameLength = AVAudioFrameCount(count)
                guard let writer else { throw AudioExtractionError.invalidPCM }
                try writer.write(from: buffer)
                chunkFrames += Int64(count)
                cursor += count
            }
        }
        // Persist a closed WAV before exposing it. Only a completed reader can promote the manifest.
        func finishChunk(flushingTail: Bool) throws -> TranscriptionAudio {
            if flushingTail && !tailSamples.isEmpty {
                try writeSlice(tailSamples[...])
                tailSamples.removeAll(keepingCapacity: true)
            }
            writer = nil
            try checkSource()
            let chunk = AudioExtractionRecord.Chunk(sourceStartFrame: chunkStart, frameCount: chunkFrames)
            records.append(chunk)
            chunkFrames = 0
            let record = AudioExtractionRecord(formatVersion: 1, identity: identity, chunks: records)
            try JSONEncoder().encode(record).write(to: partialURL, options: .atomic)
            return try chunk.audio(in: root, index: records.count - 1)
        }
        func finishAtPauseBoundary() throws -> TranscriptionAudio {
            let maxPrefix = max(0, Int(chunkLimit() - chunkFrames))
            let splitIndex = min(
                tailSamples.withUnsafeBufferPointer { SpeechActivityDetector.findBestSplitFrame(in: $0) },
                maxPrefix
            )
            let splitPrefix = tailSamples[..<splitIndex]
            let carryover = splitIndex < tailSamples.count ? Array(tailSamples[splitIndex...]) : []
            if !splitPrefix.isEmpty { try writeSlice(splitPrefix) }
            let nextStart = chunkStart + chunkFrames
            tailSamples.removeAll(keepingCapacity: true)
            let chunk = try finishChunk(flushingTail: false)
            if !carryover.isEmpty {
                try openWriter(at: nextStart)
                try writeSlice(carryover[...])
            }
            return chunk
        }
        onProgress(.extracting(fraction: Double(expectedFrame ?? 0) / Double(sourceEndFrame)))
        let clock = ContinuousClock()
        var nextProgressUpdate = clock.now + .milliseconds(200)
        // Maximum minor edit-list / codec priming overlap tolerated by skipping already-emitted frames (50 ms at 16 kHz).
        let maximumOverlapFrames: Int64 = 800
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let frames = CMSampleBufferGetNumSamples(sample)
            let time = CMSampleBufferGetPresentationTimeStamp(sample)
            guard frames > 0, time.isNumeric,
                  let description = CMSampleBufferGetFormatDescription(sample),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
                  asbd.pointee.mFormatID == kAudioFormatLinearPCM, asbd.pointee.mSampleRate == 16_000,
                  asbd.pointee.mChannelsPerFrame == 1, asbd.pointee.mBitsPerChannel == 32,
                  asbd.pointee.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  let block = CMSampleBufferGetDataBuffer(sample),
                  CMBlockBufferGetDataLength(block) == frames * MemoryLayout<Float>.size else {
                throw AudioExtractionError.invalidPCM
            }
            var presentation = CMTimeConvertScale(time, timescale: Self.sampleRate, method: .roundHalfAwayFromZero).value
            var leadingSkip = 0
            // AAC priming packets can start slightly before t = 0; drop only pre-zero frames.
            if presentation < 0 {
                let skip = min(Int64(frames), -presentation)
                leadingSkip = Int(skip)
                presentation += skip
                if leadingSkip >= frames { continue }
            }
            if let expectedFrame {
                if presentation < expectedFrame - 1 {
                    let overlap = expectedFrame - presentation
                    guard overlap <= maximumOverlapFrames else { throw AudioExtractionError.backwardTimeline }
                    let skip = min(Int64(frames - leadingSkip), overlap)
                    leadingSkip += Int(skip)
                    presentation += skip
                    if leadingSkip >= frames { continue }
                }
                // A source gap either bridges a sub-millisecond hole or starts a fresh chunk below once playability is confirmed.
            }
            let packetStart: Int64
            if let expectedFrame, abs(presentation - expectedFrame) <= 1 { packetStart = expectedFrame }
            else { packetStart = presentation }
            let availableFrames = frames - leadingSkip
            let playableFrames = min(availableFrames, Int(max(0, sourceEndFrame - packetStart)))
            guard playableFrames > 0 else { continue }
            if let expectedFrame, packetStart > expectedFrame + 1 {
                switch Self.resolveGap(expectedFrame: expectedFrame, packetStart: packetStart, hasOpenChunk: writer != nil) {
                case .bridgeSilence(let gap):
                    if !tailSamples.isEmpty {
                        tailSamples.append(contentsOf: repeatElement(0, count: gap))
                        if chunkFrames + Int64(tailSamples.count) >= chunkLimit() {
                            let chunk = try finishAtPauseBoundary()
                            try await onChunk?(chunk)
                        }
                    } else {
                        destination.initialize(repeating: 0, count: gap)
                        buffer.frameLength = AVAudioFrameCount(gap)
                        try writer?.write(from: buffer)
                        chunkFrames += Int64(gap)
                    }
                case .splitChunk:
                    if chunkFrames > 0 || !tailSamples.isEmpty {
                        let chunk = try finishChunk(flushingTail: true)
                        try await onChunk?(chunk)
                    }
                }
            }
            var offset = 0
            while offset < playableFrames {
                try Task.checkCancellation()
                if writer == nil { try openWriter(at: packetStart + Int64(offset)) }
                let limit = chunkLimit()
                let searchWindow = pauseSearchFrames(for: limit)
                let directLimit = limit - searchWindow
                let totalInChunk = chunkFrames + Int64(tailSamples.count)
                let count = min(playableFrames - offset, Int(limit - totalInChunk), Int(buffer.frameCapacity))
                guard CMBlockBufferCopyDataBytes(block, atOffset: (leadingSkip + offset) * MemoryLayout<Float>.size,
                    dataLength: count * MemoryLayout<Float>.size, destination: destination) == kCMBlockBufferNoErr else {
                    throw AudioExtractionError.invalidPCM
                }
                if chunkFrames < directLimit && tailSamples.isEmpty {
                    let directCount = min(count, Int(directLimit - chunkFrames))
                    buffer.frameLength = AVAudioFrameCount(directCount)
                    guard let writer else { throw AudioExtractionError.invalidPCM }
                    try writer.write(from: buffer)
                    chunkFrames += Int64(directCount)
                    if directCount < count {
                        tailSamples.append(contentsOf: UnsafeBufferPointer(start: destination.advanced(by: directCount),
                                                                           count: count - directCount))
                    }
                } else {
                    tailSamples.append(contentsOf: UnsafeBufferPointer(start: destination, count: count))
                }
                offset += count
                if chunkFrames + Int64(tailSamples.count) == limit, packetStart + Int64(offset) < sourceEndFrame {
                    let chunk = try finishAtPauseBoundary()
                    try await onChunk?(chunk)
                }
            }
            expectedFrame = packetStart + Int64(playableFrames)
            let sourceEndMilliseconds = Double(packetStart + Int64(playableFrames)) / 16
            guard sourceEndMilliseconds <= Double(identity.durationMilliseconds) + 1 else {
                throw AudioExtractionError.outsideMedia
            }
            let now = clock.now
            if now >= nextProgressUpdate {
                onProgress(.extracting(fraction: min(sourceEndMilliseconds / Double(identity.durationMilliseconds), 1)))
                nextProgressUpdate = now + .milliseconds(200)
            }
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { throw reader.error ?? AudioExtractionError.incompleteDecode }
        let last = (chunkFrames > 0 || !tailSamples.isEmpty) ? try finishChunk(flushingTail: true) : nil
        guard !records.isEmpty else { throw AudioExtractionError.emptyAudio }
        try checkSource()
        let result = try AudioExtractionRecord(formatVersion: 1, identity: identity, chunks: records)
            .audio(in: root, reusedCache: false)
        try FileManager.default.moveItem(at: partialURL, to: manifestURL)
        if let last { try await onChunk?(last) }
        try Task.checkCancellation()
        onProgress(.extracting(fraction: 1))
        return result
    }

    public enum CacheRemovalOutcome: Equatable, Sendable {
        case removed, absent, busy, skippedSymlink
    }

    /// Removes one media's extracted audio cache directory only when this actor is not extracting it.
    public func removeCache(for mediaID: UUID, cachesDirectory: URL = .cachesDirectory) throws -> CacheRemovalOutcome {
        guard !extracting.contains(mediaID) else { return .busy }
        let base = directory ?? cachesDirectory.appendingPathComponent(Self.directoryPath, isDirectory: true)
        let target = base.appendingPathComponent(mediaID.uuidString, isDirectory: true).standardizedFileURL
        guard target.deletingLastPathComponent().path == base.standardizedFileURL.path else { return .absent }
        if let values = try? target.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
            return .skippedSymlink
        }
        do {
            try FileManager.default.removeItem(at: target)
            return .removed
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return .absent
        }
    }

    fileprivate static func chunkURL(in directory: URL, index: Int) -> URL {
        directory.appendingPathComponent(String(format: "%06d.wav", index))
    }

    internal enum GapAction: Equatable {
        case bridgeSilence(Int)
        case splitChunk
    }

    /// Ensures whole-millisecond alignment (16-frame buckets at 16 kHz) never moves a new chunk start before `expectedFrame`.
    internal nonisolated static func resolveGap(expectedFrame: Int64, packetStart: Int64, hasOpenChunk: Bool) -> GapAction {
        let alignedStart = packetStart - (packetStart % 16)
        if hasOpenChunk, alignedStart < expectedFrame {
            return .bridgeSilence(Int(packetStart - expectedFrame))
        }
        return .splitChunk
    }
}

private struct AudioExtractionRecord: Codable {
    let formatVersion: Int
    let identity: MediaIdentity
    let chunks: [Chunk]
    struct Chunk: Codable {
        let sourceStartFrame: Int64
        let frameCount: Int64

        func audio(in directory: URL, index: Int) throws -> TranscriptionAudio {
            try TranscriptionAudio(localURL: AudioExtractor.chunkURL(in: directory, index: index),
                sourceStartMilliseconds: sourceStartFrame / 16,
                // Cover fractional milliseconds so a final PCM frame cannot become zero duration.
                durationMilliseconds: (frameCount + 15) / 16)
        }
    }

    func audio(in directory: URL, reusedCache: Bool) throws -> ExtractedAudio {
        let audio = try chunks.enumerated().map { try $0.element.audio(in: directory, index: $0.offset) }
        return ExtractedAudio(chunks: audio, reusedCache: reusedCache)
    }
}

public enum AudioExtractionError: Error, LocalizedError, Equatable {
    case invalidCache, cannotDecode, invalidPCM, backwardTimeline, outsideMedia, incompleteDecode, emptyAudio
    public var errorDescription: String? {
        switch self {
        case .invalidCache: String(localized: "音频缓存不完整或与媒体不符。", bundle: voxlineLocalizationBundle)
        case .cannotDecode: String(localized: "无法将所选音轨解码为转写音频。", bundle: voxlineLocalizationBundle)
        case .invalidPCM: String(localized: "解码输出不是有效的 16 kHz 单声道 Float32 PCM。", bundle: voxlineLocalizationBundle)
        case .backwardTimeline: String(localized: "音轨时间发生回退，提取已停止。", bundle: voxlineLocalizationBundle)
        case .outsideMedia: String(localized: "提取音频的时间超出源媒体范围。", bundle: voxlineLocalizationBundle)
        case .incompleteDecode: String(localized: "音轨解码未完整结束，未提交缓存。", bundle: voxlineLocalizationBundle)
        case .emptyAudio: String(localized: "所选音轨没有可处理的音频。", bundle: voxlineLocalizationBundle)
        }
    }
}
