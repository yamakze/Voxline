import Foundation
import VoxlineCore

/// Audio Transcriptions protocol: WAV upload and verbose_json segment timestamps.
public struct OpenAITranscriptionProvider: TranscriptionProvider {
    private let settings: TranscriptionSettings
    private let pcm16: @Sendable (TranscriptionAudio) throws -> Data
    private let apiKey: @Sendable () async throws -> String
    private let session: URLSession
    private let evidenceDirectory: URL
    private let onProgress: @Sendable (TranscriptionProgress) -> Void

    public init(settings: TranscriptionSettings, apiKey: @escaping @Sendable () async throws -> String,
                pcm16: @escaping @Sendable (TranscriptionAudio) throws -> Data, session: URLSession = .shared,
                evidenceDirectory: URL? = nil, mediaID: UUID = UUID(),
                onProgress: @escaping @Sendable (TranscriptionProgress) -> Void = { _ in }) throws {
        try settings.validate()
        guard settings.provider == .openAICompatible, settings.cloud?.protocolKind == .audioTranscriptions else { throw CloudTranscriptionError.invalidConfiguration }
        self.pcm16 = pcm16
        self.settings = settings; self.apiKey = apiKey; self.session = session; self.onProgress = onProgress
        self.evidenceDirectory = (evidenceDirectory ?? URL.cachesDirectory.appendingPathComponent(TranscriptionEvidenceCodec.directoryPath))
            .appendingPathComponent(mediaID.uuidString)
    }

    public func transcribe(audio: TranscriptionAudio) async throws -> TranscriptionEvidence {
        var evidence = TranscriptionEvidence(settings: settings, audio: audio)
        var uploadURL: URL?
        do {
            try Task.checkCancellation()
            onProgress(.readingAudio)
            let size = try audio.localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard let size, size > 0 else { throw CloudTranscriptionError.emptyAudio }
            guard size <= 25_000_000 else { throw CloudTranscriptionError.uploadTooLarge }
            let boundary = "Voxline-\(UUID().uuidString)"
            let bodyURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).multipart")
            uploadURL = bodyURL
            try writeMultipart(audio: audio, to: bodyURL, boundary: boundary)
            guard let cloud = settings.cloud else { throw CloudTranscriptionError.invalidConfiguration }
            var request = URLRequest(url: cloud.baseURL.appendingPathComponent("audio/transcriptions"))
            request.httpMethod = "POST"
            request.timeoutInterval = 300
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            let data = try await CloudAudioUpload.file(bodyURL).send(request, serviceID: cloud.serviceID,
                session: session, apiKey: apiKey, progress: onProgress, wait: { try await Task.sleep(for: .seconds($0)) })
            try FileManager.default.removeItem(at: bodyURL)
            uploadURL = nil
            CloudTranscriptionEvidence.recordResponse(data, to: evidenceDirectory)
            let result = try JSONDecoder().decode(VerboseTranscription.self, from: data)
            evidence.partialDecodedText = result.text
            evidence.cloudResult = .init(text: result.text, segments: result.segments.map {
                .init(start: $0.start, end: $0.end, text: $0.text,
                      averageLogProbability: $0.avg_logprob, noSpeechProbability: $0.no_speech_prob)
            }, timingSource: .service)
            try Task.checkCancellation()
            evidence = try CloudTranscriptionAlignment.completedEvidence(from: evidence)
            CloudTranscriptionEvidence.recordCompleted(evidence, to: evidenceDirectory)
            onProgress(.completed(segmentCount: evidence.segments.count))
            return evidence
        } catch {
            var reason = error.localizedDescription
            if let uploadURL {
                do { try FileManager.default.removeItem(at: uploadURL) }
                catch let cleanupError { reason += String(localized: " 上传临时文件清理失败：\(cleanupError.localizedDescription)", bundle: voxlineLocalizationBundle) }
            }
            throw CloudTranscriptionEvidence.fail(error: error, evidence: &evidence, directory: evidenceDirectory, reason: reason)
        }
    }

    func writeMultipart(audio: TranscriptionAudio, to url: URL, boundary: String) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: url)
        // File handles close before URLSession reads or cleanup removes the temporary body.
        defer { output.closeFile() }
        let fields = [("model", settings.modelID), ("response_format", "verbose_json"), ("timestamp_granularities[]", "segment")]
            + (settings.languageCode.map { [("language", $0)] } ?? [])
        for (name, value) in fields {
            try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        try output.write(contentsOf: pcm16(audio))
        try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }

}

private struct VerboseTranscription: Decodable {
    let text: String
    let segments: [Segment]
    struct Segment: Decodable {
        let start: Double
        let end: Double
        let text: String
        let avg_logprob: Double?
        let no_speech_prob: Double?
    }
}
