import Foundation
import OSLog
import VoxlineCore

/// Shared serialization boundary for device-local evidence from cloud protocols.
enum CloudTranscriptionEvidence {
    private static let logger = Logger(subsystem: "dev.voxline.app", category: "TranscriptionDiagnostics")

    static func completed(_ evidence: TranscriptionEvidence, directory: URL,
                          progress: @Sendable (TranscriptionProgress) -> Void) throws -> TranscriptionEvidence {
        try Task.checkCancellation()
        let result = try CloudTranscriptionAlignment.completedEvidence(from: evidence)
        do { _ = try write(result, to: directory) }
        catch { logger.error("Completed transcription diagnostics unavailable: \(error.localizedDescription)") }
        progress(.completed(segmentCount: result.segments.count))
        return result
    }

    static func recordResponse(_ data: Data, to directory: URL) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent("\(UUID()).response.json"), options: .atomic)
        } catch { logger.error("Transcription response diagnostics unavailable: \(error.localizedDescription)") }
    }

    static func write(_ evidence: TranscriptionEvidence, to directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(UUID()).json")
        try TranscriptionEvidenceCodec.encode(evidence).write(to: url, options: .atomic)
        return url
    }

    static func fail(error: Error, evidence: inout TranscriptionEvidence, directory: URL, reason: String? = nil) -> TranscriptionFailure {
        evidence.outcome = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled ? .cancelled : .failed
        evidence.failureReason = reason ?? error.localizedDescription
        do {
            return TranscriptionFailure(cause: error, evidence: evidence, evidenceURL: try write(evidence, to: directory))
        } catch let storageError {
            return TranscriptionFailure(cause: error, evidence: evidence, evidenceURL: nil, storageError: storageError.localizedDescription)
        }
    }
}
