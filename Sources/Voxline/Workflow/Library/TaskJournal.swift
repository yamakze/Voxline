import CryptoKit
import Foundation
import VoxlineCore

/// Local append-only delta journal paired with a canonical v10 `.voxline` snapshot.
/// Uses SHA-256 line checksums and a two-phase `commitSnapshot` marker for crash-safe idempotent compaction.
enum TaskJournal {
    struct RecoveryResult: Sendable {
        let task: ProcessingTask
        let snapshotDigest: String
        let lastSequence: UInt64
        let entryCount: Int
        let hasPendingEntries: Bool
        let isConflict: Bool
    }

    private enum FrameType: String, Codable {
        case header, delta, commit
    }

    private struct HeaderFrame: Codable {
        let type: FrameType
        let seq: UInt64
        let baseDigest: String
    }

    private struct DeltaFrame: Encodable {
        let type: FrameType
        let seq: UInt64
        let delta: TaskDocumentDelta
    }

    private struct CommitFrame: Codable {
        let type: FrameType
        let seq: UInt64
        let targetDigest: String
        let compactedSeq: UInt64
    }

    private struct FrameEnvelope: Decodable {
        let type: FrameType
        let seq: UInt64
        let baseDigest: String?
        let targetDigest: String?
        let compactedSeq: UInt64?
    }

    private struct DeltaEnvelope: DecodableWithConfiguration {
        let delta: TaskDocumentDelta
        private enum CodingKeys: String, CodingKey { case delta }
        init(from decoder: any Decoder, configuration: TaskParameters) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            delta = try values.decode(TaskDocumentDelta.self, forKey: .delta, configuration: configuration)
        }
    }

    private enum DecodedFrame {
        case header(baseDigest: String)
        case delta(seq: UInt64, delta: TaskDocumentDelta)
        case commit(seq: UInt64, targetDigest: String, compactedSeq: UInt64)
    }

    nonisolated static func digest(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func checksumPrefix(of data: Data) -> String {
        SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "+Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        return encoder
    }

    nonisolated private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "+Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        return decoder
    }

    nonisolated private static func frameLine(for payload: Data) -> Data {
        var line = Data(capacity: 18 + payload.count)
        line.append(contentsOf: checksumPrefix(of: payload).utf8)
        line.append(0x3A) // ':'
        line.append(payload)
        line.append(0x0A) // '\n'
        return line
    }

    nonisolated static func encodeHeaderLine(baseDigest: String) throws -> Data {
        try frameLine(for: makeEncoder().encode(HeaderFrame(type: .header, seq: 0, baseDigest: baseDigest)))
    }

    nonisolated static func encodeDeltaLine(_ delta: TaskDocumentDelta, seq: UInt64) throws -> Data {
        try frameLine(for: makeEncoder().encode(DeltaFrame(type: .delta, seq: seq, delta: delta)))
    }

    nonisolated static func encodeCommitLine(targetDigest: String, compactedSeq: UInt64, seq: UInt64) throws -> Data {
        try frameLine(for: makeEncoder().encode(CommitFrame(type: .commit, seq: seq, targetDigest: targetDigest, compactedSeq: compactedSeq)))
    }

    nonisolated static func appendEncodedDelta(_ deltaLine: Data, baseDigest: String, to journalURL: URL) throws {
        let directory = journalURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard access(directory.path, W_OK) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
        let exists = FileManager.default.fileExists(atPath: journalURL.path)
        var bytes = Data()
        if !exists {
            bytes.append(try encodeHeaderLine(baseDigest: baseDigest))
        }
        bytes.append(deltaLine)
        try appendBytes(bytes, to: journalURL)
    }

    nonisolated static func appendCommitMarker(targetDigest: String, compactedSeq: UInt64, seq: UInt64, to journalURL: URL) throws {
        let line = try encodeCommitLine(targetDigest: targetDigest, compactedSeq: compactedSeq, seq: seq)
        try appendBytes(line, to: journalURL)
    }

    nonisolated private static func appendBytes(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
                remaining -= written
            }
        }
    }

    /// Stage a full snapshot temp file off the main actor; caller appends commit marker and atomically renames on the main actor.
    nonisolated static func stageSnapshot(_ task: ProcessingTask, alongside targetURL: URL) throws -> (tempURL: URL, digest: String) {
        let data = try TaskDocumentCodec.encode(task)
        let directory = targetURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tempURL = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        try data.write(to: tempURL, options: .withoutOverwriting)
        return (tempURL, digest(of: data))
    }

    /// Two-phase compaction: record target digest in journal, atomically swap snapshot, then remove or rotate journal.
    nonisolated static func finalizeCompaction(stagedURL: URL, targetDigest: String, compactedSeq: UInt64,
                                               commitSeq: UInt64, currentSeq: UInt64,
                                               targetURL: URL, journalURL: URL,
                                               trailingLines: [Data] = []) throws {
        let journalExists = FileManager.default.fileExists(atPath: journalURL.path)
        if journalExists {
            try appendCommitMarker(targetDigest: targetDigest, compactedSeq: compactedSeq, seq: commitSeq, to: journalURL)
        }
        guard rename(stagedURL.path, targetURL.path) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try? FileManager.default.removeItem(at: stagedURL)
            throw error
        }
        if currentSeq == compactedSeq {
            if journalExists { try FileManager.default.removeItem(at: journalURL) }
        } else if journalExists {
            try rotateJournal(at: journalURL, newBaseDigest: targetDigest, trailingLines: trailingLines)
        }
    }

    nonisolated static func rotateJournal(at journalURL: URL, newBaseDigest: String, trailingLines: [Data]) throws {
        var bytes = try encodeHeaderLine(baseDigest: newBaseDigest)
        for line in trailingLines { bytes.append(line) }
        let tempURL = journalURL.appendingPathExtension("rot.\(UUID().uuidString)")
        try bytes.write(to: tempURL, options: .withoutOverwriting)
        guard rename(tempURL.path, journalURL.path) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }

    nonisolated static func verifyRegularFile(at url: URL) throws -> (size: Int64, digest: String?) {
        var st = stat()
        guard stat(url.path, &st) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT) }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw POSIXError(.EISDIR) }
        return (st.st_size, nil)
    }

    /// Reconstruct the latest task from a `.voxline` snapshot and optional local `.journal`.
    /// Idempotently cleans up or rotates the journal if a crash occurred after snapshot replacement.
    nonisolated static func recover(snapshotURL: URL, journalURL: URL, cleanStaleJournal: Bool = true) throws -> RecoveryResult {
        let diskBytes = try Data(contentsOf: snapshotURL)
        let diskDigest = digest(of: diskBytes)
        let diskTask = try TaskDocumentCodec.decode(diskBytes)
        guard FileManager.default.fileExists(atPath: journalURL.path) else {
            return RecoveryResult(task: diskTask, snapshotDigest: diskDigest, lastSequence: 0,
                                  entryCount: 0, hasPendingEntries: false, isConflict: false)
        }
        let raw = try Data(contentsOf: journalURL)
        let (frames, rawDeltaLines) = try decodeFrames(from: raw, initialParameters: diskTask.parameters)
        guard let first = frames.first, case .header(let baseDigest) = first else {
            if cleanStaleJournal { try? FileManager.default.removeItem(at: journalURL) }
            return RecoveryResult(task: diskTask, snapshotDigest: diskDigest, lastSequence: 0,
                                  entryCount: 0, hasPendingEntries: false, isConflict: false)
        }

        // Case 1: Snapshot was already swapped to a committed target before a crash cleaned up the journal.
        if let matched = frames.last(where: {
            if case .commit(_, let target, _) = $0 { return target == diskDigest }
            return false
        }), case .commit(_, _, let compactedSeq) = matched {
            var task = diskTask
            var trailingCount = 0
            var maxSeq = compactedSeq
            var trailingRawLines = [Data]()
            for frame in frames {
                if case .delta(let seq, let delta) = frame, seq > compactedSeq {
                    try delta.apply(to: &task)
                    trailingCount += 1
                    maxSeq = max(maxSeq, seq)
                    if let rawLine = rawDeltaLines[seq] { trailingRawLines.append(rawLine) }
                }
            }
            if trailingCount > 0 { try task.validate() }
            if cleanStaleJournal {
                if trailingCount == 0 {
                    try? FileManager.default.removeItem(at: journalURL)
                } else {
                    try? rotateJournal(at: journalURL, newBaseDigest: diskDigest, trailingLines: trailingRawLines)
                }
            }
            return RecoveryResult(task: task, snapshotDigest: diskDigest, lastSequence: trailingCount == 0 ? 0 : maxSeq,
                                  entryCount: trailingCount, hasPendingEntries: trailingCount > 0, isConflict: false)
        }

        // Case 2: Disk snapshot matches the journal base; replay all valid delta entries.
        if diskDigest == baseDigest {
            var task = diskTask
            var applied = 0
            var maxSeq: UInt64 = 0
            for frame in frames {
                if case .delta(let seq, let delta) = frame {
                    try delta.apply(to: &task)
                    applied += 1
                    maxSeq = max(maxSeq, seq)
                }
            }
            if applied > 0 { try task.validate() }
            return RecoveryResult(task: task, snapshotDigest: diskDigest, lastSequence: maxSeq,
                                  entryCount: applied, hasPendingEntries: applied > 0, isConflict: false)
        }

        // Case 3: Snapshot on disk was modified externally; do not blindly replay local deltas over it.
        return RecoveryResult(task: diskTask, snapshotDigest: diskDigest, lastSequence: 0,
                              entryCount: 0, hasPendingEntries: false, isConflict: true)
    }

    nonisolated private static func decodeFrames(from raw: Data, initialParameters: TaskParameters) throws -> ([DecodedFrame], [UInt64: Data]) {
        let lines = raw.split(separator: 0x0A, omittingEmptySubsequences: true)
        let decoder = makeDecoder()
        var currentParameters = initialParameters
        var frames = [DecodedFrame]()
        var rawDeltaLines = [UInt64: Data]()
        for (index, slice) in lines.enumerated() {
            let line = Data(slice)
            let isLast = index == lines.count - 1
            guard line.count > 17, line[line.index(line.startIndex, offsetBy: 16)] == 0x3A else {
                if isLast { break }
                throw CocoaError(.fileReadCorruptFile)
            }
            let expectedChecksum = String(decoding: line.prefix(16), as: UTF8.self)
            let payload = Data(line.dropFirst(17))
            guard checksumPrefix(of: payload) == expectedChecksum else {
                if isLast { break }
                throw CocoaError(.fileReadCorruptFile)
            }
            do {
                let envelope = try decoder.decode(FrameEnvelope.self, from: payload)
                switch envelope.type {
                case .header:
                    guard let baseDigest = envelope.baseDigest else { throw CocoaError(.fileReadCorruptFile) }
                    frames.append(.header(baseDigest: baseDigest))
                case .delta:
                    let decoded = try decoder.decode(DeltaEnvelope.self, from: payload, configuration: currentParameters)
                    if let updatedParams = decoded.delta.parameters { currentParameters = updatedParams }
                    frames.append(.delta(seq: envelope.seq, delta: decoded.delta))
                    var terminated = line
                    terminated.append(0x0A)
                    rawDeltaLines[envelope.seq] = terminated
                case .commit:
                    guard let target = envelope.targetDigest, let compacted = envelope.compactedSeq else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    frames.append(.commit(seq: envelope.seq, targetDigest: target, compactedSeq: compacted))
                }
            } catch {
                if isLast { break }
                throw error
            }
        }
        return (frames, rawDeltaLines)
    }
}
