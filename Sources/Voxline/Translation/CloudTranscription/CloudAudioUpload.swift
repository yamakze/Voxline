import Foundation
import VoxlineCore

enum CloudAudioUpload {
    case file(URL), json(Data)

    func send(_ original: URLRequest, serviceID: UUID, session: URLSession,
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
            if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            let delegate = AudioUploadProgress(onProgress: progress)
            let data: Data
            let response: URLResponse
            switch self {
            case .file(let url):
                (data, response) = try await session.upload(for: request, fromFile: url, delegate: delegate)
            case .json(let body):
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
