import AVFoundation
import Foundation
import os
import VoxlineCore

/// Downloads resolved remote streams and subtitles into app-managed local files so the rest of the
/// Voxline pipeline inspects, transcribes, plays back, and exports them identically to local media.
public actor RemoteMediaMaterializer {
    public static let directoryPath = "Voxline/ImportedMedia"
    public static let shared = RemoteMediaMaterializer()

    private let baseDirectoryOverride: URL?
    private let httpClient: any ResolverHTTPClient

    public init(directory: URL? = nil, httpClient: any ResolverHTTPClient = URLSessionResolverHTTPClient()) {
        self.baseDirectoryOverride = directory
        self.httpClient = httpClient
    }

    public func download(stream: ResolvedMediaStream, suggestedTitle: String,
                         onProgress: @escaping @Sendable (Double?) -> Void = { _ in }) async throws -> URL {
        guard let scheme = stream.url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw MediaResolverError.unsupportedScheme
        }
        let container = try makeContainerDirectory()
        let baseName = Self.sanitizedFilename(suggestedTitle)
        if stream.format == .hls {
            do {
                return try await exportHLS(stream: stream, baseName: baseName, container: container, onProgress: onProgress)
            } catch {
                try? FileManager.default.removeItem(at: container)
                throw error
            }
        }
        let destination = container.appendingPathComponent("\(baseName).\(stream.format.fileExtension)")
        do {
            try await downloadDirectFile(stream: stream, to: destination, onProgress: onProgress)
            return destination
        } catch {
            try? FileManager.default.removeItem(at: container)
            throw error
        }
    }

    public func downloadSubtitle(_ subtitle: ResolvedMediaSubtitle) async throws -> SubtitleImportSelection {
        let response = try await httpClient.send(ResolverHTTPRequest(
            url: subtitle.url, method: "GET", headers: subtitle.headers
        ))
        guard (200..<300).contains(response.status) else {
            throw MediaResolverError.downloadFailed("HTTP \(response.status)")
        }
        let entries = try SubtitleImporter.parse(response.body, format: subtitle.format)
        let name = "\(Self.sanitizedFilename(subtitle.label)).\(subtitle.format.rawValue)"
        return SubtitleImportSelection(entries: entries, origin: .file(name: name))
    }

    public nonisolated static func cleanup(_ urls: some Sequence<URL>) {
        for url in urls {
            let parent = url.deletingLastPathComponent()
            guard parent.deletingLastPathComponent().lastPathComponent == "ImportedMedia"
                    || parent.deletingLastPathComponent().lastPathComponent == "ImportedPhotos" else { continue }
            try? FileManager.default.removeItem(at: parent)
        }
    }

    public nonisolated static func sanitizedFilename(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.replacingOccurrences(of: #"[/\\:*?"<>|\r\n\t]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let bounded = String(stripped.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return bounded.isEmpty ? "media" : bounded
    }

    private func makeContainerDirectory() throws -> URL {
        let root: URL
        if let baseDirectoryOverride {
            root = baseDirectoryOverride
        } else {
            root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
                .appendingPathComponent(Self.directoryPath, isDirectory: true)
        }
        let container = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        return container
    }

    private func downloadDirectFile(stream: ResolvedMediaStream, to destination: URL,
                                    onProgress: @escaping @Sendable (Double?) -> Void) async throws {
        var request = URLRequest(url: stream.url)
        request.httpMethod = "GET"
        for (key, value) in stream.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let delegate = DownloadDelegate(destination: destination, onProgress: onProgress)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: request)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.setContinuation(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func exportHLS(stream: ResolvedMediaStream, baseName: String, container: URL,
                           onProgress: @escaping @Sendable (Double?) -> Void) async throws -> URL {
        var options: [String: Any] = [:]
        if !stream.headers.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = stream.headers
        }
        let asset = AVURLAsset(url: stream.url, options: options)
        let isProtected = try await asset.load(.hasProtectedContent)
        guard !isProtected else { throw MediaAccessError.protectedMedia }

        let targetAudioOnly = stream.kind == .audio
        let fileType: AVFileType = targetAudioOnly ? .m4a : .mp4
        let ext = targetAudioOnly ? "m4a" : "mp4"
        let destination = container.appendingPathComponent("\(baseName).\(ext)")
        let presets = targetAudioOnly
            ? [AVAssetExportPresetAppleM4A]
            : [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]

        var selectedSession: AVAssetExportSession?
        for preset in presets {
            if let exporter = AVAssetExportSession(asset: asset, presetName: preset),
               exporter.supportedFileTypes.contains(fileType) {
                selectedSession = exporter
                break
            }
        }
        guard let exporter = selectedSession else {
            throw MediaResolverError.hlsExportFailed(String(localized: "当前系统不支持导出此 HLS 流。", bundle: voxlineLocalizationBundle))
        }
        exporter.shouldOptimizeForNetworkUse = true
        let states = exporter.states(updateInterval: 0.25)
        let progressTask = Task {
            for await state in states {
                if case .exporting(let progress) = state {
                    onProgress(progress.fractionCompleted)
                }
            }
        }
        defer { progressTask.cancel() }

        do {
            try await exporter.export(to: destination, as: fileType)
            onProgress(1.0)
            return destination
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MediaResolverError.hlsExportFailed(error.localizedDescription)
        }
    }

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let destination: URL
        private let onProgress: @Sendable (Double?) -> Void
        private struct State {
            var continuation: CheckedContinuation<Void, any Error>?
            var moveError: Error?
            var finished = false
        }
        private let lock = OSAllocatedUnfairLock(initialState: State())

        init(destination: URL, onProgress: @escaping @Sendable (Double?) -> Void) {
            self.destination = destination
            self.onProgress = onProgress
        }

        func setContinuation(_ continuation: CheckedContinuation<Void, any Error>) {
            lock.withLock { $0.continuation = continuation }
        }

        private func finish(_ result: Result<Void, any Error>) {
            let continuation = lock.withLock { state -> CheckedContinuation<Void, any Error>? in
                guard !state.finished else { return nil }
                state.finished = true
                let cont = state.continuation
                state.continuation = nil
                return cont
            }
            continuation?.resume(with: result)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            if totalBytesExpectedToWrite > 0 {
                onProgress(min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))))
            } else {
                onProgress(nil)
            }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                lock.withLock { $0.moveError = MediaResolverError.downloadFailed("HTTP \(http.statusCode)") }
                return
            }
            do {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: location, to: destination)
            } catch {
                lock.withLock { $0.moveError = MediaResolverError.downloadFailed(error.localizedDescription) }
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            if let error {
                if (error as NSError).code == NSURLErrorCancelled {
                    finish(.failure(CancellationError()))
                } else {
                    finish(.failure(MediaResolverError.downloadFailed(error.localizedDescription)))
                }
                return
            }
            if let moveError = lock.withLock({ $0.moveError }) {
                finish(.failure(moveError))
            } else {
                onProgress(1.0)
                finish(.success(()))
            }
        }
    }
}
