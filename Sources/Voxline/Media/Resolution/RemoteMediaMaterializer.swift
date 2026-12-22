import AVFoundation
import Foundation
import os
import VoxlineCore

public struct MediaImportSource: Sendable {
    public let url: URL
    public let title: String?
    public let subtitle: SubtitleImportSelection?
    public let isManaged: Bool

    public init(url: URL, managed: Bool = false, title: String? = nil, subtitle: SubtitleImportSelection? = nil) {
        self.url = url
        self.isManaged = managed
        self.title = title
        self.subtitle = subtitle
    }
}

/// Downloads resolved remote streams and subtitles into app-managed local files so the rest of the
/// Voxline pipeline inspects, transcribes, plays back, and exports them identically to local media.
public actor RemoteMediaMaterializer {
    public static let shared = RemoteMediaMaterializer()
    private static let logger = Logger(subsystem: "dev.voxline.media", category: "Materializer")

    private let storage: ManagedMediaStore
    private let httpClient: any ResolverHTTPClient

    public init(storage: ManagedMediaStore = .shared, httpClient: any ResolverHTTPClient = URLSessionResolverHTTPClient()) {
        self.storage = storage
        self.httpClient = httpClient
    }

    public typealias Selection = (title: String, stream: ResolvedMediaStream, subtitle: ResolvedMediaSubtitle?)
    public typealias SubtitleTransformer = @Sendable (ResolvedMediaSubtitle) async throws -> String

    public func materialize(_ selections: [Selection],
                            subtitleTransformer: SubtitleTransformer? = nil,
                            progress: @escaping @Sendable (Int, Double?) -> Void) async throws -> [MediaImportSource] {
        var files = [URL]()
        do {
            var sources = [MediaImportSource]()
            for (index, selection) in selections.enumerated() {
                try Task.checkCancellation()
                progress(index, nil)
                let url = try await download(stream: selection.stream, suggestedTitle: selection.title) { progress(index, $0) }
                files.append(url)
                var subtitle: SubtitleImportSelection?
                if let selected = selection.subtitle {
                    subtitle = try await downloadSubtitle(selected, transformer: subtitleTransformer)
                }
                sources.append(.init(url: url, managed: true, title: selection.title, subtitle: subtitle))
            }
            try Task.checkCancellation()
            return sources
        } catch {
            storage.discard(files)
            throw error
        }
    }

    private func download(stream: ResolvedMediaStream, suggestedTitle: String,
                          onProgress: @escaping @Sendable (Double?) -> Void = { _ in }) async throws -> URL {
        guard let scheme = stream.url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw MediaResolverError.unsupportedScheme
        }
        let container = try storage.createContainer()
        let lease = storage.acquireLease(for: container)
        defer { lease?.release() }
        let baseName = Self.sanitizedFilename(suggestedTitle)
        do {
            if stream.format == .hls {
                return try await exportHLS(stream: stream, baseName: baseName, container: container, onProgress: onProgress)
            }
            let destination = container.appendingPathComponent("\(baseName).\(stream.format.fileExtension)")
            try await downloadDirectFile(stream: stream, to: destination, onProgress: onProgress)
            return destination
        } catch {
            do { try FileManager.default.removeItem(at: container) }
            catch let removeError as CocoaError where removeError.code == .fileNoSuchFile {}
            catch { Self.logger.error("Cannot discard failed download container: \(error.localizedDescription)") }
            throw error
        }
    }

    public func downloadSubtitle(_ subtitle: ResolvedMediaSubtitle,
                                 transformer: SubtitleTransformer? = nil) async throws -> SubtitleImportSelection {
        let entries: [SubtitleImportEntry]
        if subtitle.usesResolverTransform {
            guard let transformer else { throw SubtitleImportError.emptyFile }
            let text = try await transformer(subtitle)
            entries = try SubtitleImporter.parse(text, format: subtitle.format)
        } else {
            let response = try await httpClient.send(ResolverHTTPRequest(
                url: subtitle.url, method: "GET", headers: subtitle.headers
            ))
            guard (200..<300).contains(response.status) else {
                throw MediaResolverError.downloadFailed("HTTP \(response.status)")
            }
            entries = try SubtitleImporter.parse(response.body, format: subtitle.format)
        }
        let name = "\(Self.sanitizedFilename(subtitle.label)).\(subtitle.format.rawValue)"
        return SubtitleImportSelection(entries: entries, origin: .file(name: name))
    }

    public nonisolated static func sanitizedFilename(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.replacingOccurrences(of: #"[/\\:*?"<>|\r\n\t]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let bounded = String(stripped.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return bounded.isEmpty ? "media" : bounded
    }

    private func downloadDirectFile(stream: ResolvedMediaStream, to destination: URL,
                                    onProgress: @escaping @Sendable (Double?) -> Void) async throws {
        var request = URLRequest(url: stream.url)
        request.httpMethod = "GET"
        for (key, value) in stream.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            let (file, response) = try await session.download(for: request, delegate: DownloadDelegate(onProgress))
            defer { if FileManager.default.fileExists(atPath: file.path) { try? FileManager.default.removeItem(at: file) } }
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw MediaResolverError.downloadFailed("Non-HTTP response") }
            guard (200..<300).contains(http.statusCode) else { throw MediaResolverError.downloadFailed("HTTP \(http.statusCode)") }
            try FileManager.default.moveItem(at: file, to: destination)
            onProgress(1)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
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

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
        let onProgress: @Sendable (Double?) -> Void
        init(_ progress: @escaping @Sendable (Double?) -> Void) { onProgress = progress }

        // The async URLSession API transfers the downloaded file to its caller.
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            if totalBytesExpectedToWrite > 0 {
                onProgress(min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))))
            } else {
                onProgress(nil)
            }
        }
    }
}
