import Foundation
import OSLog
import VoxlineCore

/// Shared serialization boundary for device-local evidence from cloud protocols.
enum CloudTranscriptionEvidence {
    private static let logger = Logger(subsystem: "dev.voxline.app", category: "TranscriptionDiagnostics")

    static func directory(in root: URL?, mediaID: UUID) -> URL {
        (root ?? URL.cachesDirectory.appendingPathComponent(TranscriptionEvidenceCodec.directoryPath))
            .appendingPathComponent(mediaID.uuidString)
    }

    static func transcribe(audio: TranscriptionAudio, settings: TranscriptionSettings, directory: URL,
                           progress: @Sendable (TranscriptionProgress) -> Void,
                           upload: (CloudTranscriptionConfiguration, Int) async throws -> Data,
                           decode: (Data, inout TranscriptionEvidence) throws -> Void) async throws -> TranscriptionEvidence {
        var evidence = TranscriptionEvidence(settings: settings, audio: audio)
        do {
            try Task.checkCancellation()
            guard let cloud = settings.cloud else { throw CloudTranscriptionError.invalidConfiguration }
            if cloud.protocolKind.usesSpeechChunks && audio.isSilent {
                evidence.cloudResult = .init(text: "", segments: nil, timingSource: .audioRange)
            } else {
                if cloud.protocolKind.usesSpeechChunks && audio.durationMilliseconds > CloudTranscriptionProtocol.maxSpeechChunkMilliseconds {
                    throw CloudTranscriptionError.audioChunkTooLong
                }
                progress(.readingAudio)
                let size = try audio.localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard let size, size > 0 else { throw CloudTranscriptionError.emptyAudio }
                let data = try await upload(cloud, size)
                // Preserve paid responses even if decoding or alignment fails.
                recordResponse(data, to: directory)
                try decode(data, &evidence)
            }
            return try completed(evidence, directory: directory, progress: progress)
        } catch {
            throw fail(error: error, evidence: &evidence, directory: directory)
        }
    }

    private static func completed(_ evidence: TranscriptionEvidence, directory: URL,
                          progress: @Sendable (TranscriptionProgress) -> Void) throws -> TranscriptionEvidence {
        try Task.checkCancellation()
        let result = try CloudTranscriptionAlignment.completedEvidence(from: evidence)
        do { _ = try write(result, to: directory) }
        catch { logger.error("Completed transcription diagnostics unavailable: \(error.localizedDescription)") }
        progress(.completed(segmentCount: result.segments.count))
        return result
    }

    private static func recordResponse(_ data: Data, to directory: URL) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent("\(UUID()).response.json"), options: .atomic)
        } catch { logger.error("Transcription response diagnostics unavailable: \(error.localizedDescription)") }
    }

    private static func write(_ evidence: TranscriptionEvidence, to directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(UUID()).json")
        try TranscriptionEvidenceCodec.encode(evidence).write(to: url, options: .atomic)
        return url
    }

    private static func fail(error: Error, evidence: inout TranscriptionEvidence, directory: URL) -> TranscriptionFailure {
        evidence.outcome = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled ? .cancelled : .failed
        evidence.failureReason = error.localizedDescription
        do {
            return TranscriptionFailure(cause: error, evidence: evidence, evidenceURL: try write(evidence, to: directory))
        } catch let storageError {
            return TranscriptionFailure(cause: error, evidence: evidence, evidenceURL: nil, storageError: storageError.localizedDescription)
        }
    }
}
