import Foundation
import VoxlineCore

/// ElevenLabs Speech-to-Text (`POST /v1/speech-to-text`) with word timestamps, speaker diarization and keyterms.
public struct ElevenLabsTranscriptionProvider: TranscriptionProvider {
    private static let disallowedKeytermChars = CharacterSet(charactersIn: "<>{}[]\\")
    private let settings: TranscriptionSettings
    private let encodeAudio: @Sendable (TranscriptionAudio) throws -> CloudEncodedAudio
    private let apiKey: @Sendable () async throws -> String
    private let session: URLSession
    private let evidenceDirectory: URL
    private let onProgress: @Sendable (TranscriptionProgress) -> Void
    private let wait: @Sendable (TimeInterval) async throws -> Void

    public init(settings: TranscriptionSettings, apiKey: @escaping @Sendable () async throws -> String,
                encodeAudio: @escaping @Sendable (TranscriptionAudio) throws -> CloudEncodedAudio,
                session: URLSession = .shared, evidenceDirectory: URL? = nil, mediaID: UUID = UUID(),
                onProgress: @escaping @Sendable (TranscriptionProgress) -> Void = { _ in },
                wait: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) throws {
        try settings.validate()
        guard settings.provider == .openAICompatible, settings.cloud?.protocolKind == .elevenLabs else {
            throw CloudTranscriptionError.invalidConfiguration
        }
        self.settings = settings
        self.apiKey = apiKey
        self.encodeAudio = encodeAudio
        self.session = session
        self.onProgress = onProgress
        self.wait = wait
        self.evidenceDirectory = (evidenceDirectory ?? URL.cachesDirectory.appendingPathComponent(TranscriptionEvidenceCodec.directoryPath))
            .appendingPathComponent(mediaID.uuidString)
    }

    public func transcribe(audio: TranscriptionAudio, context: TranscriptionRunContext = .empty) async throws -> TranscriptionEvidence {
        var evidence = TranscriptionEvidence(settings: settings, audio: audio)
        var uploadURL: URL?
        do {
            try Task.checkCancellation()
            onProgress(.readingAudio)
            let size = try audio.localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard let size, size > 0 else { throw CloudTranscriptionError.emptyAudio }
            let encoded = try encodeAudio(audio)
            guard !encoded.data.isEmpty else { throw CloudTranscriptionError.emptyAudio }
            let boundary = "Voxline-\(UUID().uuidString)"
            let bodyURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).multipart")
            uploadURL = bodyURL
            try writeMultipart(encoded: encoded, to: bodyURL, boundary: boundary)
            guard let cloud = settings.cloud else { throw CloudTranscriptionError.invalidConfiguration }
            var request = URLRequest(url: cloud.baseURL.appendingPathComponent("speech-to-text"))
            request.httpMethod = "POST"
            request.timeoutInterval = 300
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            let data = try await CloudAudioUpload.file(bodyURL).send(request, serviceID: cloud.serviceID,
                session: session, authorization: .xiAPIKey, apiKey: apiKey, progress: onProgress, wait: wait)
            try FileManager.default.removeItem(at: bodyURL)
            uploadURL = nil
            CloudTranscriptionEvidence.recordResponse(data, to: evidenceDirectory)
            let parsed = try JSONDecoder().decode(ElevenLabsResponse.self, from: data)
            evidence.partialDecodedText = parsed.text
            evidence.detectedLanguage = parsed.language_code
            let segments = Self.groupSegments(from: parsed.words)
            let transcript = segments.isEmpty ? parsed.text : segments.map(\.text).joined()
            evidence.cloudResult = .init(text: transcript, segments: segments, timingSource: .service)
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

    func writeMultipart(encoded: CloudEncodedAudio, to url: URL, boundary: String) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: url)
        defer { output.closeFile() }
        var fields: [(String, String)] = [
            ("model_id", settings.modelID),
            ("diarize", "true"),
            ("timestamps_granularity", "word")
        ]
        if let language = settings.languageCode { fields.append(("language_code", language)) }
        for term in CloudPromptKeyterms.parse(settings.prompt, maxCount: 100, maxLength: 50,
                                              disallowedCharacters: Self.disallowedKeytermChars) {
            fields.append(("keyterms", term))
        }
        for (name, value) in fields {
            try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(encoded.filename)\"\r\nContent-Type: \(encoded.contentType)\r\n\r\n".utf8))
        try output.write(contentsOf: encoded.data)
        try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }

    private static func groupSegments(from tokens: [ElevenLabsResponse.Word]?) -> [CloudTranscriptionResult.Segment] {
        guard let tokens, !tokens.isEmpty else { return [] }
        // Merge spacing tokens onto adjacent words so each segment preserves exact word timing and spacing.
        var segments: [CloudTranscriptionResult.Segment] = []
        var currentWords: [CloudTranscriptionResult.Word] = []
        var currentSpeaker: String?
        var pendingLeadingSpace = ""

        func flush() {
            guard let first = currentWords.first, let last = currentWords.last else { return }
            let text = currentWords.map(\.text).joined()
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                segments.append(.init(start: first.start, end: last.end, text: text,
                                      words: currentWords, speaker: normalizedSpeaker(currentSpeaker)))
            }
            currentWords.removeAll(keepingCapacity: true)
        }

        for token in tokens {
            if token.type == "audio_event" { continue }
            if token.type == "spacing" || token.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if !currentWords.isEmpty {
                    let last = currentWords[currentWords.count - 1]
                    currentWords[currentWords.count - 1] = .init(text: last.text + token.text,
                                                                 start: last.start, end: last.end, probability: last.probability)
                } else {
                    pendingLeadingSpace += token.text
                }
                continue
            }
            guard let start = token.start, let end = token.end else { continue }
            let speakerChanged = !currentWords.isEmpty && token.speaker_id != currentSpeaker
            let longPause = currentWords.last.map { start - $0.end >= 1.0 } ?? false
            if speakerChanged || longPause {
                flush()
                pendingLeadingSpace = ""
            }
            if currentWords.isEmpty { currentSpeaker = token.speaker_id }
            let wordText = pendingLeadingSpace + token.text
            pendingLeadingSpace = ""
            currentWords.append(.init(text: wordText, start: start, end: max(start, end), probability: 1.0))
        }
        flush()
        return segments
    }

    private static func normalizedSpeaker(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if raw.lowercased().hasPrefix("speaker_"), let number = Int(raw.dropFirst("speaker_".count)) {
            return "Speaker \(number + 1)"
        }
        return raw
    }
}

private struct ElevenLabsResponse: Decodable {
    let language_code: String?
    let text: String
    let words: [Word]?

    struct Word: Decodable {
        let text: String
        let start: Double?
        let end: Double?
        let type: String
        let speaker_id: String?
    }
}
