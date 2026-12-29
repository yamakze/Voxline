import CryptoKit
import Foundation
import VoxlineCore

public enum TaskJournalError: Error, LocalizedError, Equatable, Sendable {
    case snapshotConflict
    public var errorDescription: String? {
        String(localized: "任务文件已被外部修改，已保留原始文件与未合并的本地增量日志。", bundle: voxlineLocalizationBundle)
    }
}

/// Local append-only delta journal paired with a canonical v10 `.voxline` snapshot.
/// Uses SHA-256 line checksums and a two-phase `commit` marker for crash-safe idempotent compaction.
enum TaskJournal {
    struct RecoveryResult: Sendable {
        let task: ProcessingTask
        let snapshotDigest: String
        let lastSequence: UInt64
        let entryCount: Int
        let approxBytes: Int
        var hasPendingEntries: Bool { entryCount > 0 }
    }

    private enum Frame: Encodable, DecodableWithConfiguration {
        case header(baseDigest: String)
        case delta(seq: UInt64, delta: TaskDocumentDelta)
        case commit(seq: UInt64, targetDigest: String, compactedSeq: UInt64)

        private enum FrameType: String, Codable { case header, delta, commit }
        private enum CodingKeys: String, CodingKey { case type, seq, baseDigest, delta, targetDigest, compactedSeq }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .header(let baseDigest):
                try c.encode(FrameType.header, forKey: .type); try c.encode(UInt64(0), forKey: .seq)
                try c.encode(baseDigest, forKey: .baseDigest)
            case .delta(let seq, let delta):
                try c.encode(FrameType.delta, forKey: .type); try c.encode(seq, forKey: .seq)
                try c.encode(delta, forKey: .delta)
            case .commit(let seq, let targetDigest, let compactedSeq):
                try c.encode(FrameType.commit, forKey: .type); try c.encode(seq, forKey: .seq)
                try c.encode(targetDigest, forKey: .targetDigest); try c.encode(compactedSeq, forKey: .compactedSeq)
            }
        }

        init(from decoder: any Decoder, configuration: TaskParameters) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            switch try c.decode(FrameType.self, forKey: .type) {
            case .header: self = .header(baseDigest: try c.decode(String.self, forKey: .baseDigest))
            case .delta:
                self = .delta(seq: try c.decode(UInt64.self, forKey: .seq),
                              delta: try c.decode(TaskDocumentDelta.self, forKey: .delta, configuration: configuration))
            case .commit:
                self = .commit(seq: try c.decode(UInt64.self, forKey: .seq),
                               targetDigest: try c.decode(String.self, forKey: .targetDigest),
                               compactedSeq: try c.decode(UInt64.self, forKey: .compactedSeq))
            }
        }
    }

    nonisolated static func digest(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func checksumPrefix(of data: Data) -> String {
        SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func encodeLine(_ frame: Frame) throws -> Data {
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "+Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        let payload = try encoder.encode(frame)
        var line = Data(capacity: 18 + payload.count)
        line.append(contentsOf: checksumPrefix(of: payload).utf8)
        line.append(0x3A); line.append(payload); line.append(0x0A)
        return line
    }

    nonisolated static func encodeDeltaLine(_ delta: TaskDocumentDelta, seq: UInt64) throws -> Data {
        try encodeLine(.delta(seq: seq, delta: delta))
    }

    nonisolated static func appendEncodedDelta(_ deltaLine: Data, baseDigest: String, to journalURL: URL) throws {
        let directory = journalURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // POSIX O_APPEND on an existing file does not check parent directory write permission.
        guard access(directory.path, W_OK) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES) }
        var bytes = Data()
        if !FileManager.default.fileExists(atPath: journalURL.path) {
            bytes.append(try encodeLine(.header(baseDigest: baseDigest)))
        }
        bytes.append(deltaLine)
        try appendBytes(bytes, to: journalURL)
    }

    nonisolated static func appendCommitMarker(targetDigest: String, compactedSeq: UInt64, seq: UInt64, to journalURL: URL) throws {
        try appendBytes(try encodeLine(.commit(seq: seq, targetDigest: targetDigest, compactedSeq: compactedSeq)), to: journalURL)
    }

    nonisolated private static func appendBytes(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
            }
        }
    }

    nonisolated private static func atomicRename(from tempURL: URL, to targetURL: URL) throws {
        guard rename(tempURL.path, targetURL.path) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }

    nonisolated static func stageSnapshot(_ task: ProcessingTask, alongside targetURL: URL) throws -> (tempURL: URL, digest: String) {
        try stageSnapshot(data: try TaskDocumentCodec.encode(task), alongside: targetURL)
    }

    nonisolated static func stageSnapshot(data: Data, alongside targetURL: URL) throws -> (tempURL: URL, digest: String) {
        let directory = targetURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tempURL = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        try data.write(to: tempURL, options: .withoutOverwriting)
        return (tempURL, digest(of: data))
    }

    /// Two-phase compaction: record target digest in journal, atomically swap snapshot, then remove or rotate journal.
    nonisolated static func finalizeCompaction(stagedURL: URL, targetDigest: String, compactedSeq: UInt64,
                                               commitSeq: UInt64, currentSeq: UInt64,
                                               targetURL: URL, journalURL: URL, trailingLines: [Data] = [],
                                               expectedBase: String? = nil) throws {
        // Check the on-disk baseline before altering either file, including explicit full saves.
        let journalExists = FileManager.default.fileExists(atPath: journalURL.path)
        do {
            if let expectedBase, try digest(of: Data(contentsOf: targetURL)) != expectedBase {
                throw TaskJournalError.snapshotConflict
            }
            if journalExists {
                try appendCommitMarker(targetDigest: targetDigest, compactedSeq: compactedSeq, seq: commitSeq, to: journalURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: stagedURL)
            throw error
        }
        try atomicRename(from: stagedURL, to: targetURL)
        guard journalExists else { return }
        if currentSeq == compactedSeq { try FileManager.default.removeItem(at: journalURL) }
        else { try rotateJournal(at: journalURL, newBaseDigest: targetDigest, trailingLines: trailingLines) }
    }

    /// Unified full-snapshot replacement: uses two-phase commit whenever a companion journal exists.
    @discardableResult
    nonisolated static func replaceSnapshot(data: Data, targetURL: URL, journalURL: URL?, lastSeq: UInt64? = nil, expectedBase: String? = nil) throws -> String {
        if let journalURL, expectedBase != nil || FileManager.default.fileExists(atPath: journalURL.path) {
            let (stagedURL, targetDigest) = try stageSnapshot(data: data, alongside: targetURL)
            let compactedSeq = lastSeq ?? .max
            try finalizeCompaction(stagedURL: stagedURL, targetDigest: targetDigest, compactedSeq: compactedSeq,
                                   commitSeq: lastSeq.map { $0 + 1 } ?? 0, currentSeq: compactedSeq,
                                   targetURL: targetURL, journalURL: journalURL, expectedBase: expectedBase)
            return targetDigest
        }
        try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: targetURL, options: .atomic)
        return digest(of: data)
    }

    nonisolated static func rotateJournal(at journalURL: URL, newBaseDigest: String, trailingLines: [Data]) throws {
        var bytes = try encodeLine(.header(baseDigest: newBaseDigest))
        for line in trailingLines { bytes.append(line) }
        let tempURL = journalURL.appendingPathExtension("rot.\(UUID().uuidString)")
        try bytes.write(to: tempURL, options: .withoutOverwriting)
        try atomicRename(from: tempURL, to: journalURL)
    }

    nonisolated static func verifyRegularFile(at url: URL) throws {
        var st = stat()
        guard stat(url.path, &st) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT) }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw POSIXError(.EISDIR) }
    }

    /// Reconstruct the latest task from a `.voxline` snapshot and optional local `.journal`.
    /// Idempotently cleans up, rotates, or truncates torn tails when `cleanStaleJournal` is true.
    nonisolated static func recover(snapshotURL: URL, journalURL: URL, cleanStaleJournal: Bool = true) throws -> RecoveryResult {
        let diskBytes = try Data(contentsOf: snapshotURL)
        let diskDigest = digest(of: diskBytes)
        let diskTask = try TaskDocumentCodec.decode(diskBytes)
        guard FileManager.default.fileExists(atPath: journalURL.path) else {
            return RecoveryResult(task: diskTask, snapshotDigest: diskDigest, lastSequence: 0, entryCount: 0, approxBytes: 0)
        }
        let raw = try Data(contentsOf: journalURL)
        let decoded = try decodeFrames(from: raw, parameters: diskTask.parameters)
        guard let first = decoded.frames.first, case .header(let baseDigest) = first else {
            if cleanStaleJournal { try FileManager.default.removeItem(at: journalURL) }
            return RecoveryResult(task: diskTask, snapshotDigest: diskDigest, lastSequence: 0, entryCount: 0, approxBytes: 0)
        }
        let replayAfterSeq: UInt64
        let matchedCommit: Bool
        if let matched = decoded.frames.last(where: {
            if case .commit(_, let target, _) = $0 { return target == diskDigest }
            return false
        }), case .commit(_, _, let compactedSeq) = matched {
            replayAfterSeq = compactedSeq; matchedCommit = true
        } else if diskDigest == baseDigest {
            replayAfterSeq = 0; matchedCommit = false
        } else {
            throw TaskJournalError.snapshotConflict
        }
        var task = diskTask, appliedCount = 0, maxSeq = replayAfterSeq, approxBytes = 0
        var trailingLines = [Data]()
        for frame in decoded.frames {
            guard case .delta(let seq, let delta) = frame, seq > replayAfterSeq else { continue }
            try delta.apply(to: &task)
            appliedCount += 1
            maxSeq = max(maxSeq, seq)
            if let rawLine = decoded.rawDeltaLines[seq] {
                trailingLines.append(rawLine)
                approxBytes += rawLine.count
            }
        }
        if appliedCount > 0 { try task.validate() }
        if cleanStaleJournal {
            if appliedCount == 0 {
                try FileManager.default.removeItem(at: journalURL)
            } else if matchedCommit {
                try rotateJournal(at: journalURL, newBaseDigest: diskDigest, trailingLines: trailingLines)
            } else if decoded.validByteCount < raw.count {
                // Truncate torn tail so future appends never concatenate onto a corrupt line.
                guard truncate(journalURL.path, off_t(decoded.validByteCount)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        return RecoveryResult(task: task, snapshotDigest: diskDigest,
                              lastSequence: appliedCount == 0 ? 0 : maxSeq,
                              entryCount: appliedCount, approxBytes: appliedCount == 0 ? 0 : approxBytes)
    }

    nonisolated private static func decodeFrames(from raw: Data, parameters: TaskParameters) throws -> (
        frames: [Frame], rawDeltaLines: [UInt64: Data], validByteCount: Int
    ) {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "+Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        var frames = [Frame](), rawDeltaLines = [UInt64: Data]()
        var offset = raw.startIndex, validByteCount = 0
        while offset < raw.endIndex {
            let newline = raw[offset...].firstIndex(of: 0x0A)
            let lineEnd = newline ?? raw.endIndex
            let nextOffset = newline.map { raw.index(after: $0) } ?? raw.endIndex
            let isLast = nextOffset == raw.endIndex
            let line = Data(raw[offset..<lineEnd])
            if line.isEmpty {
                offset = nextOffset
                if newline != nil { validByteCount = raw.distance(from: raw.startIndex, to: nextOffset) }
                continue
            }
            // Any incomplete or checksum-mismatched final record is treated as a torn tail; mid-log corruption fails explicitly.
            guard newline != nil, line.count > 17, line[line.index(line.startIndex, offsetBy: 16)] == 0x3A,
                  checksumPrefix(of: Data(line.dropFirst(17))) == String(decoding: line.prefix(16), as: UTF8.self) else {
                if isLast { break }
                throw CocoaError(.fileReadCorruptFile)
            }
            // A verified payload that cannot be decoded must survive for diagnosis.
            let frame = try decoder.decode(Frame.self, from: Data(line.dropFirst(17)), configuration: parameters)
            frames.append(frame)
            if case .delta(let seq, _) = frame {
                var terminated = line; terminated.append(0x0A)
                rawDeltaLines[seq] = terminated
            }
            validByteCount = raw.distance(from: raw.startIndex, to: nextOffset)
            offset = nextOffset
        }
        return (frames, rawDeltaLines, validByteCount)
    }
}
