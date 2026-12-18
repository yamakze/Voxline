import Foundation
import VoxlineCore

public enum BuiltinMediaResolvers {
    public static let directID = "dev.voxline.direct"

    public static let directManifest = MediaResolverManifest(
        id: directID,
        name: "Direct URL",
        version: "1.0.0",
        summary: String(localized: "直接识别 MP4、MOV、M4V、M4A、MP3、WAV 静态直链及 HLS 播放列表。", bundle: voxlineLocalizationBundle),
        author: "Voxline",
        hosts: ["*"]
    )

    enum Script: String, CaseIterable {
        case podcast, bilibili, remoteBridge

        func source() throws -> String {
            guard let url = voxlineLocalizationBundle.url(forResource: rawValue, withExtension: "js") else {
                throw MediaResolverError.invalidScript("\(rawValue).js")
            }
            return try String(contentsOf: url, encoding: .utf8)
        }
    }

    public static func resolveDirect(input: MediaResolverInput,
                                     httpClient: any ResolverHTTPClient) async throws -> ResolvedMediaCollection {
        guard let scheme = input.url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw MediaResolverError.unsupportedScheme
        }
        var format = ResolvedMediaFormat.from(pathExtension: input.url.pathExtension)
        var finalURL = input.url
        var byteCount: Int64?
        var suggestedFileName: String?

        // Probe headers to discover redirected URL, Content-Type, filename, and byte size.
        do {
            let probe = try await probeHeaders(url: input.url, httpClient: httpClient)
            guard (200..<300).contains(probe.status) else { throw MediaResolverError.networkFailed("HTTP \(probe.status)") }
            finalURL = probe.url
            if let contentType = probe.headers["content-type"],
               let mimeFormat = ResolvedMediaFormat.from(mimeType: contentType) {
                format = mimeFormat
            } else if format == nil {
                format = ResolvedMediaFormat.from(pathExtension: finalURL.pathExtension)
            }
            let size = probe.status == 206 ? probe.headers["content-range"]?.split(separator: "/").last.map(String.init)
                : probe.headers["content-length"]
            if let size, let length = Int64(size), length > 0 {
                byteCount = length
            }
            if let disposition = probe.headers["content-disposition"] {
                suggestedFileName = parseDispositionFilename(disposition)
            }
        } catch {
            try Task.checkCancellation()
            // Some signed direct URLs allow only GET. A known file extension still permits a full download.
            if format == nil { throw error }
        }

        guard let resolvedFormat = format else {
            throw MediaResolverError.emptyResult
        }
        let rawName = suggestedFileName ?? finalURL.deletingPathExtension().lastPathComponent
        let title = rawName.isEmpty || rawName == "/" ? (finalURL.host ?? "Direct Media") : rawName
        let kind: TaskMediaKind = input.preferAudioOnly && resolvedFormat == .hls ? .audio : resolvedFormat.defaultKind
        let stream = ResolvedMediaStream(
            label: resolvedFormat.rawValue.uppercased(),
            kind: kind,
            format: resolvedFormat,
            url: finalURL,
            byteCount: byteCount
        )
        return ResolvedMediaCollection(
            resolverID: directID,
            resolverName: directManifest.name,
            title: title,
            items: [ResolvedMediaItem(title: title, streams: [stream])]
        )
    }

    private static func probeHeaders(url: URL, httpClient: any ResolverHTTPClient) async throws -> ResolverHTTPResponse {
        let head = try await httpClient.send(ResolverHTTPRequest(url: url, method: "HEAD"))
        if (200..<400).contains(head.status) { return head }
        if head.status == 405 || head.status == 403 || head.status == 501 {
            return try await httpClient.send(ResolverHTTPRequest(url: url, method: "GET", headers: ["Range": "bytes=0-0"]))
        }
        return head
    }

    private static func parseDispositionFilename(_ header: String) -> String? {
        if let starRange = header.range(of: #"filename\*\s*=\s*(?:UTF-8''|utf-8'')([^;]+)"#, options: .regularExpression) {
            let match = String(header[starRange])
            if let eq = match.range(of: "''") {
                let raw = String(match[eq.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                return (raw.removingPercentEncoding ?? raw).deletingFileExtension
            }
        }
        if let range = header.range(of: #"filename\s*=\s*"?([^";]+)"?"#, options: .regularExpression) {
            let match = String(header[range])
            if let eq = match.firstIndex(of: "=") {
                let raw = String(match[match.index(after: eq)...]).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                return raw.deletingFileExtension
            }
        }
        return nil
    }

}

private extension String {
    var deletingFileExtension: String {
        URL(fileURLWithPath: self).deletingPathExtension().lastPathComponent
    }
}
