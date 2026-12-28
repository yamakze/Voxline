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
        if let audioURL = stream.audioURL {
            let videoFile = container.appending(path: ".video-track.mp4")
            let audioFile = container.appending(path: ".audio-track.m4a")
            let audio = ResolvedMediaStream(label: stream.label, kind: .audio, format: .m4a, url: audioURL, headers: stream.headers)
            // A lone DASH selection shares the three-transfer budget between both tracks.
            // Multi-part imports already parallelize selections, so keep their tracks serial.
            let progress = OSAllocatedUnfairLock(initialState: [0.0, 0.0])
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (index, track) in [stream, audio].enumerated() {
                    let file = index == 0 ? videoFile : audioFile
                    group.addTask {
                        try await self.downloadDirectFile(stream: track, session: session, to: file,
                                                          allowRanges: allowRanges && index == 0) { fraction in
                            guard let fraction else { return }
                            progress.withLock {
                                $0[index] = fraction
                                onProgress($0[0] * 0.8 + $0[1] * 0.15)
                            }
                        }
                    }
                    if !allowRanges { try await group.next() }
                }
                while try await group.next() != nil {}
            }
            try Task.checkCancellation()
            onProgress(0.95)
            let composition = AVMutableComposition()
            for (file, type) in [(videoFile, AVMediaType.video), (audioFile, .audio)] {
                let asset = AVURLAsset(url: file)
                guard let source = try await asset.loadTracks(withMediaType: type).first,
                      let track = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
                else { throw MediaResolverError.downloadFailed(AVError(.invalidSourceMedia).localizedDescription) }
                let range = try await source.load(.timeRange)
                try track.insertTimeRange(range, of: source, at: range.start)
                if type == .video { track.preferredTransform = try await source.load(.preferredTransform) }
            }
            guard let mux = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough),
                  mux.supportedFileTypes.contains(.mp4) else { throw MediaResolverError.downloadFailed(AVError(.exportFailed).localizedDescription) }
            try await mux.export(to: destination, as: .mp4)
            for file in [videoFile, audioFile] { try FileManager.default.removeItem(at: file) }
        } else {
            try await downloadDirectFile(stream: stream, session: session, to: destination, allowRanges: allowRanges, onProgress: onProgress)
        }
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
            let threshold: Int64 = 16 * 1_048_576
            var size = stream.byteCount
            if allowRanges, size.map({ $0 >= threshold }) ?? (stream.audioURL != nil),
               request.value(forHTTPHeaderField: "Range") == nil {
                var support = stream.rangeSupport
                if support == .unknown {
                    var probe = request
                    probe.httpMethod = "HEAD"
                    probe.timeoutInterval = 5
                    do {
                        if let response = try await session.data(for: probe).1 as? HTTPURLResponse,
                           response.statusCode == 200, size == nil || response.expectedContentLength == size {
                            size = response.expectedContentLength
                            support = .init(acceptsBytes: response.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes",
                                            etag: response.value(forHTTPHeaderField: "ETag"))
                        }
                    } catch let error as URLError where error.code != .cancelled {
                        // HEAD is optional for signed URLs. The original GET remains authoritative.
                        try Task.checkCancellation()
                    }
                }
                if let size, size >= threshold, case .supported(let tag) = support {
                    try await downloadRanges(request, session: session, size: size, tag: tag, parts: stream.audioURL == nil ? 3 : 2,
                                             destination: destination, onProgress: onProgress)
                    return
                }
            }
            let (file, response) = try await session.download(for: request, delegate: DownloadProgress(onProgress))
            defer { if FileManager.default.fileExists(atPath: file.path) { try? FileManager.default.removeItem(at: file) } }
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw MediaResolverError.downloadFailed("Non-HTTP response") }
            guard (200..<300).contains(http.statusCode) else { throw MediaResolverError.downloadFailed("HTTP \(http.statusCode)") }
            try FileManager.default.moveItem(at: file, to: destination)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        }
    }

    private func downloadRanges(_ request: URLRequest, session: URLSession, size: Int64, tag: String, parts: Int,
                                destination: URL, onProgress: @escaping @Sendable (Double?) -> Void) async throws {
        // Each task owns a separate file offset in the same unpublished media container.
        try Data().write(to: destination, options: .withoutOverwriting)
        let length = size / Int64(parts)
        let progress = DownloadProgress(onProgress)
        try await withThrowingDiscardingTaskGroup { group in
            for index in 0..<parts {
                let start = length * Int64(index)
                let end = index == parts - 1 ? size - 1 : start + length - 1
                group.addTask {
                    var part = request
                    part.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                    part.setValue(tag, forHTTPHeaderField: "If-Range")
                    let output = try FileHandle(forWritingTo: destination)
                    try output.seek(toOffset: UInt64(start))
                    let pending = OSAllocatedUnfairLock<URLSessionDataTask?>(initialState: nil)
                    try await withTaskCancellationHandler {
                        try Task.checkCancellation()
                        try await withCheckedThrowingContinuation { continuation in
                            let task = session.dataTask(with: part)
                            task.delegate = RangeWriter(output: output, range: start...end, size: size, tag: tag,
                                                        progress: progress, continuation: continuation)
                            pending.withLock { $0 = task }
                            if Task.isCancelled { task.cancel() } else { task.resume() }
                        }
                    } onCancel: {
                        pending.withLock { $0 }?.cancel()
                    }
                    try output.close()
                }
            }
        }
    }

    // URLSession serializes the delegate callbacks. Reject changed or ignored ranges before writing any body.
    private final class RangeWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let output: FileHandle
        let range: ClosedRange<Int64>
        let size: Int64
        let tag: String
        let progress: DownloadProgress
        let continuation: CheckedContinuation<Void, any Error>
        var received = 0
        var failure: Error?

        init(output: FileHandle, range: ClosedRange<Int64>, size: Int64, tag: String,
             progress: DownloadProgress, continuation: CheckedContinuation<Void, any Error>) {
            self.output = output
            self.range = range
            self.size = size
            self.tag = tag
            self.progress = progress
            self.continuation = continuation
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse, http.statusCode == 206,
                  http.value(forHTTPHeaderField: "ETag") == tag,
                  http.value(forHTTPHeaderField: "Content-Range") == "bytes \(range.lowerBound)-\(range.upperBound)/\(size)" else {
                failure = MediaResolverError.downloadFailed(URLError(.badServerResponse).localizedDescription)
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard failure == nil else { return }
            do {
                guard data.count <= range.count - received else { throw URLError(.badServerResponse) }
                try output.write(contentsOf: data)
                received += data.count
                progress.advance(bytes: Int64(data.count), total: size)
            } catch {
                failure = error
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error = failure ?? error { continuation.resume(throwing: error) }
            else if received != range.count { continuation.resume(throwing: URLError(.badServerResponse)) }
            else { continuation.resume() }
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
            return destination
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MediaResolverError.hlsExportFailed(error.localizedDescription)
        }
    }

    private final class DownloadProgress: NSObject, URLSessionDownloadDelegate {
        let onProgress: @Sendable (Double?) -> Void
        private let progress = OSAllocatedUnfairLock(initialState: (bytes: Int64(0), next: ContinuousClock.now))

        init(_ progress: @escaping @Sendable (Double?) -> Void) {
            onProgress = progress
        }

        // The async URLSession API transfers the downloaded file to its caller.
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            advance(bytes: bytesWritten, total: totalBytesExpectedToWrite)
        }

        func advance(bytes: Int64, total: Int64) {
            guard total > 0 else { return }
            let fraction: Double? = progress.withLock {
                $0.bytes += bytes
                let now = ContinuousClock.now
                guard now >= $0.next else { return nil }
                $0.next = now.advanced(by: .milliseconds(100))
                return min(0.99, Double($0.bytes) / Double(total))
            }
            if let fraction { onProgress(fraction) }
        }
    }
}
