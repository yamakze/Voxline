import Foundation
import OSLog
import VoxlineCore

enum CloudAuthorizationHeader: Sendable {
    case bearer, token, xiAPIKey

    func apply(key: String, to request: inout URLRequest) {
        guard !key.isEmpty else { return }
        switch self {
        case .bearer: request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        case .token: request.setValue("Token \(key)", forHTTPHeaderField: "Authorization")
        case .xiAPIKey: request.setValue(key, forHTTPHeaderField: "xi-api-key")
        }
    }
}

enum CloudPromptKeyterms {
    static func parse(_ prompt: String?, maxCount: Int, maxLength: Int,
                      disallowedCharacters: CharacterSet = []) -> [String] {
        guard let prompt else { return [] }
        let separators = CharacterSet(charactersIn: "\r\n,;，；、")
        var seen = Set<String>()
        var terms: [String] = []
        for raw in prompt.components(separatedBy: separators) {
            let cleaned = String(raw.unicodeScalars.filter { !disallowedCharacters.contains($0) })
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, cleaned.count <= maxLength else { continue }
            let key = cleaned.lowercased()
            if seen.insert(key).inserted {
                terms.append(cleaned)
                if terms.count == maxCount { break }
            }
        }
        return terms
    }
}

public struct CloudEncodedAudio: Sendable {
    public let data: Data
    public let filename: String
    public let contentType: String

    public init(data: Data, filename: String, contentType: String) {
        self.data = data
        self.filename = filename
        self.contentType = contentType
    }

    func writeMultipart(fields: [(String, String)], to url: URL, boundary: String) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: url)
        // File handles close before URLSession reads or cleanup removes the temporary body.
        defer { output.closeFile() }
        for (name, value) in fields {
            try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: \(contentType)\r\n\r\n".utf8))
        try output.write(contentsOf: data)
        try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }
}

enum CloudAudioUpload {
    case file(URL), data(Data)

    static func sendMultipart(to url: URL, serviceID: UUID, session: URLSession,
                              authorization: CloudAuthorizationHeader = .bearer,
                              apiKey: @Sendable () async throws -> String,
                              progress: @escaping @Sendable (TranscriptionProgress) -> Void,
                              wait: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
                              write: (URL, String) throws -> Void) async throws -> Data {
        let boundary = "Voxline-\(UUID().uuidString)"
        let body = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).multipart")
        defer {
            // Cleanup failures must not discard a paid response or obscure the original transport error.
            do { try FileManager.default.removeItem(at: body) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { /* Body creation failed. */ }
            catch { Logger(subsystem: "dev.voxline.app", category: "CloudUpload").error("Multipart cleanup failed: \(error)") }
        }
        try write(body, boundary)
        var request = URLRequest(url: url, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        return try await CloudAudioUpload.file(body).send(request, serviceID: serviceID, session: session,
            authorization: authorization, apiKey: apiKey, progress: progress, wait: wait)
    }

    func send(_ original: URLRequest, serviceID: UUID, session: URLSession,
              authorization: CloudAuthorizationHeader = .bearer,
              apiKey: @Sendable () async throws -> String,
              progress: @escaping @Sendable (TranscriptionProgress) -> Void,
              wait: @Sendable (TimeInterval) async throws -> Void) async throws -> Data {
        var attempt = 0
        while true {
            try await CloudRequestScope.current?.waitForCapacity(serviceID)
            try Task.checkCancellation()
            // A service can be edited during backoff. Recheck the frozen endpoint and current credential.
            let key = try await apiKey()
            try Task.checkCancellation()
            var request = original
            authorization.apply(key: key, to: &request)
            let delegate = AudioUploadProgress(onProgress: progress)
            let data: Data
            let response: URLResponse
            switch self {
            case .file(let url):
                (data, response) = try await session.upload(for: request, fromFile: url, delegate: delegate)
            case .data(let body):
                (data, response) = try await session.upload(for: request, from: body, delegate: delegate)
            }
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw CloudTranscriptionError.invalidResponse }
            if (200..<300).contains(http.statusCode) {
                await CloudRequestScope.current?.uploaded(serviceID)
                return data
            }
            // Only replay an explicit transient HTTP rejection. A transport timeout can follow a paid upload.
            guard HTTPRetryDelay.transientStatuses.contains(http.statusCode), attempt < 3 else {
                throw CloudTranscriptionError.http(status: http.statusCode, requestID: http.value(forHTTPHeaderField: "x-request-id"))
            }
            attempt += 1
            let delay = HTTPRetryDelay.seconds(retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                                                attempt: attempt, jitter: Double.random(in: 0...1))
            if http.statusCode == 429 || http.statusCode == 503 {
                await CloudRequestScope.current?.throttle(serviceID, seconds: delay)
            }
            progress(.retryingAudio(attempt: attempt, delaySeconds: delay))
            try await wait(delay)
        }
    }
}

final class AudioUploadProgress: NSObject, URLSessionTaskDelegate, Sendable {
    let onProgress: @Sendable (TranscriptionProgress) -> Void
    init(onProgress: @escaping @Sendable (TranscriptionProgress) -> Void) { self.onProgress = onProgress }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        onProgress(.uploadingAudio(sentBytes: totalBytesSent, totalBytes: totalBytesExpectedToSend))
        if totalBytesExpectedToSend > 0, totalBytesSent == totalBytesExpectedToSend { onProgress(.awaitingTranscription) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // A new destination must be configured explicitly before uploading audio or authentication.
        completionHandler(nil)
    }
}
