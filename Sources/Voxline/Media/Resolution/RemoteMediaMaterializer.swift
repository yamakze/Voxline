import AVFoundation
import Foundation
import os
import VoxlineCore

public struct MediaImportSource: Sendable {
    public let url: URL
    public let title: String?
    public let subtitle: SubtitleImportSelection?
    public let lease: ManagedMediaLease?
    public var isManaged: Bool { lease != nil }

    public init(url: URL, lease: ManagedMediaLease? = nil, title: String? = nil, subtitle: SubtitleImportSelection? = nil) {
        self.url = url
        self.lease = lease
        self.title = title
        self.subtitle = subtitle
    }
}

/// Downloads resolved remote streams and subtitles into app-managed local files so the rest of the
/// Voxline pipeline inspects, transcribes, plays back, and exports them identically to local media.
public actor RemoteMediaMaterializer {
    public static let shared = RemoteMediaMaterializer()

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
        // Reuse CDN connections within this import, without carrying cookies between selected streams.
        let configuration = URLSessionConfiguration.ephemeral
        if selections.count > 1 {
            configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil
        }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var files = [URL]()
        do {
            // Keep native HLS exports serial. Direct downloads share a three-transfer budget.
            let limit = selections.contains { $0.stream.format == .hls } ? 1 : 3
            return try await withThrowingTaskGroup(of: (Int, MediaImportSource).self) { group in
                var sources = [(Int, MediaImportSource)]()
                for (index, selection) in selections.enumerated() {
                    if index >= limit, let finished = try await group.next() { sources.append(finished) }
                    try Task.checkCancellation()
                    let (container, lease) = try storage.createLeasedContainer()
                    files.append(container)
                    group.addTask {
                        progress(index, nil)
                        let url = try await self.download(in: container, session: session, stream: selection.stream,
                                                          suggestedTitle: selection.title, allowRanges: selections.count == 1) {
                            progress(index, $0)
                        }
                        var subtitle: SubtitleImportSelection?
                        if let selected = selection.subtitle {
                            subtitle = try await self.downloadSubtitle(selected, transformer: subtitleTransformer)
                        }
                        progress(index, 1)
                        return (index, MediaImportSource(url: url, lease: lease, title: selection.title, subtitle: subtitle))
                    }
                }
                for try await finished in group { sources.append(finished) }
                try Task.checkCancellation()
                return sources.sorted { $0.0 < $1.0 }.map(\.1)
            }
        } catch {
            storage.discard(files)
            throw error
        }
    }

    private func download(in container: URL, session: URLSession, stream: ResolvedMediaStream, suggestedTitle: String, allowRanges: Bool,
                          onProgress: @escaping @Sendable (Double?) -> Void) async throws -> URL {
        guard let scheme = stream.url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw MediaResolverError.unsupportedScheme
        }
        let baseName = Self.sanitizedFilename(suggestedTitle)
        if stream.format == .hls {
            return try await exportHLS(stream: stream, baseName: baseName, container: container, onProgress: onProgress)
        }
        let destination = container.appendingPathComponent("\(baseName).\(stream.format.fileExtension)")
        try await downloadDirectFile(stream: stream, session: session, to: destination, allowRanges: allowRanges, onProgress: onProgress)
        return destination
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

    private func downloadDirectFile(stream: ResolvedMediaStream, session: URLSession, to destination: URL, allowRanges: Bool,
                                    onProgress: @escaping @Sendable (Double?) -> Void) async throws {
        var request = URLRequest(url: stream.url)
        request.httpMethod = "GET"
        for (key, value) in stream.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            // Only split a lone large download when the server identifies a stable representation.
            if allowRanges, let size = stream.byteCount, size >= 16 * 1_048_576,
               request.value(forHTTPHeaderField: "Range") == nil {
                var support = stream.rangeSupport
                if support == .unknown {
                    var probe = request
                    probe.httpMethod = "HEAD"
                    probe.timeoutInterval = 5
                    do {
                        if let response = try await session.data(for: probe).1 as? HTTPURLResponse,
                           response.statusCode == 200, response.expectedContentLength == size {
                            support = .init(acceptsBytes: response.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes",
                                            etag: response.value(forHTTPHeaderField: "ETag"))
                        }
                    } catch let error as URLError where error.code != .cancelled {
                        // HEAD is optional for signed URLs. The original GET remains authoritative.
                        try Task.checkCancellation()
                    }
                }
                if case .supported(let tag) = support {
                    try await downloadRanges(request, session: session, size: size, tag: tag,
                                             destination: destination, onProgress: onProgress)
                    return
                }
            }
            let (file, response) = try await session.download(for: request, delegate: DownloadDelegate(onProgress))
            defer { if FileManager.default.fileExists(atPath: file.path) { try? FileManager.default.removeItem(at: file) } }
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw MediaResolverError.downloadFailed("Non-HTTP response") }
            guard (200..<300).contains(http.statusCode) else { throw MediaResolverError.downloadFailed("HTTP \(http.statusCode)") }
            try FileManager.default.moveItem(at: file, to: destination)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        }
    }

    private func downloadRanges(_ request: URLRequest, session: URLSession, size: Int64, tag: String,
                                destination: URL, onProgress: @escaping @Sendable (Double?) -> Void) async throws {
        let delegate = DownloadDelegate(onProgress, size: size)
        let files = [destination, destination.appendingPathExtension("1"), destination.appendingPathExtension("2")]
        let length = size / Int64(files.count)
        try await withThrowingDiscardingTaskGroup { group in
            for (index, target) in files.enumerated() {
                let start = length * Int64(index)
                let end = index == files.count - 1 ? size - 1 : start + length - 1
                group.addTask {
                    var part = request
                    part.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                    part.setValue(tag, forHTTPHeaderField: "If-Range")
                    let (file, response) = try await session.download(for: part, delegate: delegate)
                    defer { if FileManager.default.fileExists(atPath: file.path) { try? FileManager.default.removeItem(at: file) } }
                    try Task.checkCancellation()
                    guard let http = response as? HTTPURLResponse, http.statusCode == 206,
                          http.value(forHTTPHeaderField: "ETag") == tag,
                          http.value(forHTTPHeaderField: "Content-Range") == "bytes \(start)-\(end)/\(size)",
                          try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(end - start + 1) else {
                        throw MediaResolverError.downloadFailed(URLError(.badServerResponse).localizedDescription)
                    }
                    try FileManager.default.moveItem(at: file, to: target)
                }
            }
        }
        let output = try FileHandle(forWritingTo: destination)
        try output.seekToEnd()
        for part in files.dropFirst() {
            let input = try FileHandle(forReadingFrom: part)
            while let data = try input.read(upToCount: 1_048_576) {
                try Task.checkCancellation()
                try output.write(contentsOf: data)
            }
            try input.close()
            try FileManager.default.removeItem(at: part)
        }
        try output.close()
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
            return destination
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MediaResolverError.hlsExportFailed(error.localizedDescription)
        }
    }

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
        let onProgress: @Sendable (Double?) -> Void
        let size: Int64?
        private let progress = OSAllocatedUnfairLock(initialState: (bytes: Int64(0), next: ContinuousClock.now))

        init(_ progress: @escaping @Sendable (Double?) -> Void, size: Int64? = nil) {
            onProgress = progress
            self.size = size
        }

        // The async URLSession API transfers the downloaded file to its caller.
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            let total = size ?? totalBytesExpectedToWrite
            guard total > 0 else { return }
            let fraction: Double? = progress.withLock {
                $0.bytes += bytesWritten
                let now = ContinuousClock.now
                guard now >= $0.next else { return nil }
                $0.next = now.advanced(by: .milliseconds(100))
                return min(0.99, Double($0.bytes) / Double(total))
            }
            if let fraction { onProgress(fraction) }
        }
    }
}
