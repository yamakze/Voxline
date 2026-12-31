import AVFoundation
internal import CTinyASR
import Darwin
import Foundation
import OSLog
import VoxlineCore

public struct TinyASRTranscriptionProvider: TranscriptionProvider {
    private static let logger = Logger(subsystem: "dev.voxline", category: "TinyASR")
    private let settings: TranscriptionSettings
    private let store: TinyASRModelStore
    private let pack: TinyASRPack
    private let language: String
    private let progress: @Sendable (TranscriptionProgress) -> Void

    public init(settings: TranscriptionSettings, store: TinyASRModelStore = .shared,
                progress: @escaping @Sendable (TranscriptionProgress) -> Void) throws {
        try settings.validate()
        guard settings.provider == .tinyASR, let language = settings.languageCode,
              let pack = TinyASRPack.pack(for: language) else { throw DomainValidationError.invalidSourceLanguage }
        self.settings = settings
        self.store = store
        self.language = language
        self.pack = pack
        self.progress = progress
    }

    private static let threadCount: UInt32 = {
        var performanceCores: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &performanceCores, &size, nil, 0) == 0, performanceCores > 0 {
            return UInt32(performanceCores)
        }
        return UInt32(min(4, max(1, ProcessInfo.processInfo.activeProcessorCount)))
    }()

    struct Word: Decodable, Equatable {
        let text: String
        let start, end: Double
        var join: Bool? = nil
    }

    private static func errorText(_ buffer: [CChar]) -> String? {
        let bytes = buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:))
        let message = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? nil : message
    }

    @concurrent public func transcribe(audio: TranscriptionAudio, context: TranscriptionRunContext) async throws -> TranscriptionEvidence {
        do {
            try Task.checkCancellation()
            progress(.loadingModel)
            return try await store.withInstalledPack(pack) { packURL, vadURL in
                try await Self.recognize(audio: audio, settings: settings, language: language,
                                         packURL: packURL, vadURL: vadURL, progress: progress)
            }
        } catch let failure as TranscriptionFailure {
            throw failure
        } catch {
            var evidence = TranscriptionEvidence(settings: settings, audio: audio)
            evidence.outcome = Task.isCancelled || error is CancellationError ? .cancelled : .failed
            evidence.failureReason = error.localizedDescription
            throw TranscriptionFailure(cause: error, evidence: evidence, evidenceURL: nil)
        }
    }

    @concurrent private static func recognize(audio: TranscriptionAudio, settings: TranscriptionSettings,
                                              language: String, packURL: URL, vadURL: URL,
                                              progress: @Sendable (TranscriptionProgress) -> Void) async throws -> TranscriptionEvidence {
        var evidence = TranscriptionEvidence(settings: settings, audio: audio)
        do {
            try Task.checkCancellation()
            var error = [CChar](repeating: 0, count: 1024)
            guard let model = tinyasr_load_file(packURL.path, vadURL.path, &error, error.count) else {
                if let detail = errorText(error) { logger.error("tinyasr_load_file failed: \(detail, privacy: .public)") }
                throw TinyASRError.invalidPack
            }
            defer { tinyasr_free(model) }
            tinyasr_set_threads(model, threadCount)
            guard let file = tinyasr_file_new(model, language, 4, &error, error.count) else {
                if let detail = errorText(error) { logger.error("tinyasr_file_new failed: \(detail, privacy: .public)") }
                throw TinyASRError.invalidPack
            }
            defer { tinyasr_file_free(file) }
            progress(.readingAudio)
            let input = try AVAudioFile(forReading: audio.localURL, commonFormat: .pcmFormatFloat32, interleaved: false)
            let format = input.processingFormat
            guard format.sampleRate == 16_000, format.channelCount == 1,
                  let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000),
                  let samples = pcm.floatChannelData?[0] else { throw TranscriptionInputError.invalidAudio }
            let decoder = JSONDecoder()
            var normalizer = SegmentNormalizer(offset: Double(audio.sourceStartMilliseconds) / 1000,
                                               duration: Double(audio.durationMilliseconds) / 1000)
            var count = 0
            func drain() throws {
                while true {
                    try Task.checkCancellation()
                    guard let json = tinyasr_file_next(file) else { break }
                    let words = try decoder.decode([Word].self, from: Data(bytes: json, count: strlen(json)))
                    guard !words.isEmpty else { continue }
                    normalizer.append(words, to: &evidence.segments)
                    count += words.count
                    progress(.decoding(tokenCount: count))
                }
            }
            // Feed one continuous file session per extractor checkpoint. TinyASR owns VAD and finalization.
            while input.framePosition < input.length {
                try Task.checkCancellation()
                try input.read(into: pcm, frameCount: pcm.frameCapacity)
                guard pcm.frameLength > 0 else { throw TranscriptionInputError.invalidAudio }
                tinyasr_file_push(file, samples, Int(pcm.frameLength))
                try drain()
            }
            try Task.checkCancellation()
            tinyasr_file_finish(file)
            try drain()
            evidence.outcome = .completed
            progress(.completed(segmentCount: evidence.segments.count))
            return evidence
        } catch {
            evidence.outcome = Task.isCancelled || error is CancellationError ? .cancelled : .failed
            evidence.failureReason = error.localizedDescription
            throw TranscriptionFailure(cause: error, evidence: evidence, evidenceURL: nil)
        }
    }

    /// TinyASR pads the tail to 40 ms frames and advances each unit by at least one frame without clamping to audio duration.
    /// Keep raw words for the active tail segment so subsequent overrunning pieces merge and compress once.
    struct SegmentNormalizer {
        let offset: Double
        let upper: Double
        private var lastTail: (startFloor: Double, shift: Double, words: [Word])?

        init(offset: Double, duration: Double) {
            self.offset = offset
            self.upper = offset + duration
        }

        mutating func append(_ words: [Word], to segments: inout [RawTranscriptionSegment]) {
            guard !words.isEmpty, upper > offset else { return }
            let previousEnd = segments.last?.endSeconds ?? offset
            let firstRawStart = max(0, words[0].start)
            let candidateStart = max(previousEnd, offset + firstRawStart)
            let exhausted = Self.roundedMilliseconds(upper) - Self.roundedMilliseconds(candidateStart) < 1

            if exhausted, var tail = lastTail, !segments.isEmpty {
                segments.removeLast()
                tail.words.append(contentsOf: words)
                lastTail = tail
                segments.append(makeSegment(from: tail.words, startFloor: tail.startFloor, shift: tail.shift))
                return
            }

            let startFloor = exhausted ? offset : candidateStart
            let shift = exhausted ? firstRawStart : 0
            lastTail = (startFloor, shift, words)
            segments.append(makeSegment(from: words, startFloor: startFloor, shift: shift))
        }

        private func makeSegment(from words: [Word], startFloor: Double, shift: Double) -> RawTranscriptionSegment {
            let rawEnd = words.reduce(startFloor) { max($0, offset + max(0, $1.start, $1.end) - shift) }
            let compressed = rawEnd > upper
            let scale = compressed ? max(upper - startFloor, 0.001) / max(rawEnd - startFloor, 0.001) : 1.0
            var text = ""
            var timings: [RawWordTiming] = []
            timings.reserveCapacity(words.count)
            var rawCursor = startFloor
            var cursor = startFloor
            var previousChar: Character?
            var collapsed = false
            for word in words {
                let spacer = Self.needsSpace(after: previousChar, before: word.text.first, join: word.join == true) ? " " : ""
                let token = spacer + word.text
                text.append(token)
                previousChar = word.text.last ?? previousChar

                let rawStart = max(rawCursor, offset + max(0, word.start) - shift)
                let rawWordEnd = max(rawStart, offset + max(0, word.start, word.end) - shift)
                rawCursor = rawWordEnd

                let start: Double
                let end: Double
                if compressed {
                    start = min(upper, max(cursor, startFloor + (rawStart - startFloor) * scale))
                    end = min(upper, max(start, startFloor + (rawWordEnd - startFloor) * scale))
                    if Self.roundedMilliseconds(end) <= Self.roundedMilliseconds(start) { collapsed = true }
                } else {
                    start = rawStart
                    end = rawWordEnd
                }
                cursor = end
                timings.append(RawWordTiming(text: token, startSeconds: start, endSeconds: end, probability: nil))
            }
            let segmentEnd = min(upper, max(cursor, startFloor + 0.001))
            if compressed, collapsed {
                return RawTranscriptionSegment(startSeconds: startFloor, endSeconds: segmentEnd, text: text, words: nil)
            }
            if let last = timings.last, Self.roundedMilliseconds(last.endSeconds) <= Self.roundedMilliseconds(startFloor) {
                timings[timings.count - 1] = RawWordTiming(text: last.text, startSeconds: last.startSeconds,
                                                           endSeconds: segmentEnd, probability: nil)
            }
            return RawTranscriptionSegment(startSeconds: startFloor, endSeconds: segmentEnd, text: text, words: timings)
        }

        private static func roundedMilliseconds(_ seconds: Double) -> Int64 {
            Int64((seconds * 1000).rounded())
        }

        private static func needsSpace(after previous: Character?, before next: Character?, join: Bool) -> Bool {
            guard !join, let previous, let next, !previous.isWhitespace, !next.isWhitespace else { return false }
            return !(isSpaceFreeScript(previous) && isSpaceFreeScript(next))
        }

        private static func isSpaceFreeScript(_ character: Character) -> Bool {
            character.unicodeScalars.contains { scalar in
                (0x2E80...0xA4CF).contains(scalar.value) || (0xF900...0xFAFF).contains(scalar.value) ||
                (0xFE10...0xFE6F).contains(scalar.value) || (0xFF00...0xFF60).contains(scalar.value) ||
                (0x20000...0x3FFFF).contains(scalar.value)
            }
        }
    }
}
