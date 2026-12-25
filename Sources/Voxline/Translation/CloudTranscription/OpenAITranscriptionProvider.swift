import Foundation
import VoxlineCore

public struct CloudEncodedAudio: Sendable {
    public let data: Data
    public let filename: String
    public let contentType: String

    public init(data: Data, filename: String, contentType: String) {
        self.data = data
        self.filename = filename
        self.contentType = contentType
    }
}

/// Audio Transcriptions protocol supporting verbose_json (word + segment timestamps) and diarized_json (speaker segments).
public struct OpenAITranscriptionProvider: TranscriptionProvider {
    private let settings: TranscriptionSettings
    private let encodeAudio: @Sendable (TranscriptionAudio) throws -> CloudEncodedAudio
    private let apiKey: @Sendable () async throws -> String
    private let session: URLSession
    private let evidenceDirectory: URL
    private let onProgress: @Sendable (TranscriptionProgress) -> Void

    public init(settings: TranscriptionSettings, apiKey: @escaping @Sendable () async throws -> String,
                encodeAudio: @escaping @Sendable (TranscriptionAudio) throws -> CloudEncodedAudio,
                session: URLSession = .shared, evidenceDirectory: URL? = nil, mediaID: UUID = UUID(),
                onProgress: @escaping @Sendable (TranscriptionProgress) -> Void = { _ in }) throws {
        try settings.validate()
        guard settings.provider == .openAICompatible,
              let kind = settings.cloud?.protocolKind,
              kind == .audioTranscriptions || kind == .openAIDiarize else {
            throw CloudTranscriptionError.invalidConfiguration
        }
        self.encodeAudio = encodeAudio
        self.settings = settings
        self.apiKey = apiKey
        self.session = session
        self.onProgress = onProgress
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
            guard encoded.data.count <= 25_000_000 else { throw CloudTranscriptionError.uploadTooLarge }
            let boundary = "Voxline-\(UUID().uuidString)"
            let bodyURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).multipart")
            uploadURL = bodyURL
            try writeMultipart(encoded: encoded, to: bodyURL, boundary: boundary)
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
            let result = try JSONDecoder().decode(TranscriptionResponse.self, from: data)
            evidence.partialDecodedText = result.text
            evidence.detectedLanguage = result.language
            let mappedSegments = Self.buildSegments(from: result)
            evidence.cloudResult = .init(text: result.text, segments: mappedSegments, timingSource: .service)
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
        // File handles close before URLSession reads or cleanup removes the temporary body.
        defer { output.closeFile() }
        let isDiarize = settings.cloud?.protocolKind == .openAIDiarize
        var fields: [(String, String)] = [("model", settings.modelID)]
        if isDiarize {
            fields.append(("response_format", "diarized_json"))
        } else {
            fields.append(("response_format", "verbose_json"))
            fields.append(("timestamp_granularities[]", "segment"))
            fields.append(("timestamp_granularities[]", "word"))
            fields.append(("temperature", "0"))
        }
        if let language = settings.languageCode { fields.append(("language", language)) }
        if let prompt = settings.prompt { fields.append(("prompt", prompt)) }
        for (name, value) in fields {
            try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(encoded.filename)\"\r\nContent-Type: \(encoded.contentType)\r\n\r\n".utf8))
        try output.write(contentsOf: encoded.data)
        try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }

    private static func buildSegments(from response: TranscriptionResponse) -> [CloudTranscriptionResult.Segment] {
        let topWords = response.words ?? []
        var cursor = 0
        return response.segments.map { segment in
            let candidateWords: [TranscriptionResponse.Word]
            if let nested = segment.words, !nested.isEmpty {
                candidateWords = nested
            } else if !topWords.isEmpty {
                var slice: [TranscriptionResponse.Word] = []
                while cursor < topWords.count {
                    let word = topWords[cursor]
                    if word.start >= segment.end + 0.05 && !slice.isEmpty { break }
                    if word.end <= segment.start - 0.15 { cursor += 1; continue }
                    if word.start <= segment.end + 0.05 {
                        slice.append(word)
                        cursor += 1
                    } else {
                        break
                    }
                }
                candidateWords = slice
            } else {
                candidateWords = []
            }
            let alignedWords = alignWords(candidateWords, to: segment.text)
            return CloudTranscriptionResult.Segment(
                start: segment.start, end: segment.end, text: segment.text,
                words: alignedWords, speaker: segment.speaker,
                averageLogProbability: segment.avg_logprob, noSpeechProbability: segment.no_speech_prob
            )
        }
    }

    /// Re-attaches punctuation and spacing from `segmentText` onto word timings so text stays 100% lossless.
    static func alignWords(_ words: [TranscriptionResponse.Word], to segmentText: String) -> [CloudTranscriptionResult.Word]? {
        guard !words.isEmpty else { return nil }
        var aligned: [CloudTranscriptionResult.Word] = []
        aligned.reserveCapacity(words.count)
        var searchStart = segmentText.startIndex
        for word in words {
            let token = word.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            guard let range = segmentText.range(of: token, options: [.caseInsensitive], range: searchStart..<segmentText.endIndex) else {
                return nil
            }
            let prefix = segmentText[searchStart..<range.lowerBound]
            if !prefix.isEmpty, !aligned.isEmpty,
               let firstNonSpace = prefix.firstIndex(where: { !$0.isWhitespace }) {
                let punctuationPart = prefix[prefix.startIndex..<prefix.endIndex]
                // Attach trailing punctuation belonging to the previous word before any leading space of this word.
                if firstNonSpace == prefix.startIndex {
                    let splitAt = prefix.firstIndex(where: \.isWhitespace) ?? prefix.endIndex
                    let prevSuffix = String(prefix[prefix.startIndex..<splitAt])
                    let nextPrefix = String(prefix[splitAt..<prefix.endIndex])
                    let previous = aligned[aligned.count - 1]
                    aligned[aligned.count - 1] = .init(text: previous.text + prevSuffix,
                                                       start: previous.start, end: previous.end, probability: previous.probability)
                    aligned.append(.init(text: nextPrefix + String(segmentText[range]),
                                         start: word.start, end: word.end, probability: word.probability))
                } else {
                    aligned.append(.init(text: String(punctuationPart) + String(segmentText[range]),
                                         start: word.start, end: word.end, probability: word.probability))
                }
            } else {
                aligned.append(.init(text: String(prefix) + String(segmentText[range]),
                                     start: word.start, end: word.end, probability: word.probability))
            }
            searchStart = range.upperBound
        }
        guard !aligned.isEmpty else { return nil }
        if searchStart < segmentText.endIndex {
            let tail = String(segmentText[searchStart..<segmentText.endIndex])
            let last = aligned[aligned.count - 1]
            aligned[aligned.count - 1] = .init(text: last.text + tail, start: last.start, end: last.end, probability: last.probability)
        }
        return aligned
    }
}

struct TranscriptionResponse: Decodable {
    let text: String
    let language: String?
    let segments: [Segment]
    let words: [Word]?

    struct Segment: Decodable {
        let start: Double
        let end: Double
        let text: String
        let speaker: String?
        let avg_logprob: Double?
        let no_speech_prob: Double?
        let words: [Word]?
    }

    struct Word: Decodable {
        let word: String
        let start: Double
        let end: Double
        let probability: Double?
    }
}
