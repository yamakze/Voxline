import Foundation
import VoxlineCore

public struct MediaResolverSettingField: Codable, Equatable, Identifiable, Sendable {
    public var id: String { key }
    public let key: String
    public let label: String
    public let placeholder: String?
    public let secret: Bool
    public let required: Bool
    public let defaultValue: String?

    public init(key: String, label: String, placeholder: String? = nil, secret: Bool = false,
                required: Bool = false, defaultValue: String? = nil) {
        self.key = key
        self.label = label
        self.placeholder = placeholder
        self.secret = secret
        self.required = required
        self.defaultValue = defaultValue
    }
}

public struct MediaResolverManifest: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let version: String
    public let summary: String?
    public let author: String?
    public let hosts: [String]
    private let pathPatterns: [NSRegularExpression?]
    public let settings: [MediaResolverSettingField]

    public init(id: String, name: String, version: String, summary: String? = nil, author: String? = nil,
                hosts: [String], pathPatterns: [String] = [], settings: [MediaResolverSettingField] = []) {
        self.id = id
        self.name = name
        self.version = version
        self.summary = summary
        self.author = author
        self.hosts = hosts
        self.pathPatterns = pathPatterns.map { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
        self.settings = settings
    }

    public func validate() throws {
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty,
              trimmedID.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
            throw MediaResolverError.invalidManifest(String(localized: "解析器 ID 仅允许字母、数字、点、下划线和连字符。", bundle: voxlineLocalizationBundle))
        }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MediaResolverError.invalidManifest(String(localized: "解析器名称不能为空。", bundle: voxlineLocalizationBundle))
        }
        guard !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MediaResolverError.invalidManifest(String(localized: "解析器版本不能为空。", bundle: voxlineLocalizationBundle))
        }
        guard !hosts.isEmpty else {
            throw MediaResolverError.invalidManifest(String(localized: "解析器至少需要声明一个匹配域名。", bundle: voxlineLocalizationBundle))
        }
        var seenKeys = Set<String>()
        for field in settings {
            let key = field.key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, seenKeys.insert(key).inserted else {
                throw MediaResolverError.invalidManifest(String(localized: "解析器配置项键名无效或重复。", bundle: voxlineLocalizationBundle))
            }
            guard !field.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MediaResolverError.invalidManifest(String(localized: "解析器配置项标签不能为空。", bundle: voxlineLocalizationBundle))
            }
        }
        if pathPatterns.contains(nil) {
            throw MediaResolverError.invalidManifest(String(localized: "解析器路径匹配规则无效。", bundle: voxlineLocalizationBundle))
        }
    }

    /// Higher specificity wins during automatic routing:
    /// exact host (300+) > wildcard suffix (200+) > wildcard path guess (60) > global wildcard (10).
    /// Scores >= 200 indicate an explicit site match whose errors should not silently fall back.
    public func matchSpecificity(for url: URL) -> Int? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        var bestHostScore: Int?
        for rawPattern in hosts {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if pattern == host {
                bestHostScore = max(bestHostScore ?? 0, 300)
            } else if pattern.hasPrefix("*.") {
                let suffix = String(pattern.dropFirst(2))
                if host == suffix || host.hasSuffix(".\(suffix)") {
                    bestHostScore = max(bestHostScore ?? 0, 200)
                }
            } else if pattern == "*" {
                bestHostScore = max(bestHostScore ?? 0, 10)
            }
        }
        guard let hostScore = bestHostScore else { return nil }
        guard !pathPatterns.isEmpty else { return hostScore }
        let target = url.path + (url.query.map { "?\($0)" } ?? "")
        let range = NSRange(target.startIndex..., in: target)
        let matchedPath = pathPatterns.contains { pattern in
            pattern?.firstMatch(in: target, range: range) != nil
        }
        guard matchedPath else { return hostScore >= 200 ? hostScore : nil }
        return hostScore + 50
    }
}

public enum ResolvedMediaFormat: String, Codable, CaseIterable, Sendable {
    case mp4, mov, m4v, m4a, mp3, wav, hls

    public var defaultKind: TaskMediaKind {
        switch self {
        case .mp4, .mov, .m4v, .hls: .video
        case .m4a, .mp3, .wav: .audio
        }
    }

    public var fileExtension: String {
        switch self {
        case .hls: "mp4"
        default: rawValue
        }
    }

    public static func from(mimeType: String) -> Self? {
        let normalized = mimeType.split(separator: ";").first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch normalized {
        case "video/mp4": return .mp4
        case "video/quicktime": return .mov
        case "video/x-m4v": return .m4v
        case "audio/mp4", "audio/x-m4a", "audio/m4a", "audio/aac": return .m4a
        case "audio/mpeg", "audio/mp3": return .mp3
        case "audio/wav", "audio/x-wav", "audio/wave": return .wav
        case "application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl": return .hls
        default: return nil
        }
    }

    public static func from(pathExtension: String) -> Self? {
        switch pathExtension.lowercased() {
        case "mp4": .mp4
        case "mov": .mov
        case "m4v": .m4v
        case "m4a": .m4a
        case "mp3": .mp3
        case "wav": .wav
        case "m3u8": .hls
        default: nil
        }
    }
}

public struct ResolvedMediaStream: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let label: String
    public let kind: TaskMediaKind
    public let format: ResolvedMediaFormat
    public let url: URL
    public let headers: [String: String]
    public let byteCount: Int64?
    public let audioURL: URL?
    var rangeSupport = RangeSupport.unknown

    enum RangeSupport: Equatable, Sendable {
        case unknown, unsupported, supported(etag: String)

        init(acceptsBytes: Bool, etag: String?) {
            if acceptsBytes, let etag, etag.hasPrefix("\""), etag.hasSuffix("\"") {
                self = .supported(etag: etag)
            } else {
                self = .unsupported
            }
        }
    }

    public init(id: UUID = UUID(), label: String, kind: TaskMediaKind, format: ResolvedMediaFormat,
                url: URL, headers: [String: String] = [:], byteCount: Int64? = nil, audioURL: URL? = nil) {
        self.id = id
        self.label = label
        self.kind = kind
        self.format = format
        self.url = url
        self.headers = headers
        self.byteCount = byteCount
        self.audioURL = audioURL
    }
}

public struct ResolvedMediaSubtitle: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let label: String
    public let language: String?
    public let format: SubtitleFileFormat
    public let url: URL
    public let headers: [String: String]
    public let usesResolverTransform: Bool

    public init(id: UUID = UUID(), label: String, language: String? = nil, format: SubtitleFileFormat,
                url: URL, headers: [String: String] = [:], usesResolverTransform: Bool = false) {
        self.id = id
        self.label = label
        self.language = language
        self.format = format
        self.url = url
        self.headers = headers
        self.usesResolverTransform = usesResolverTransform
    }
}

public struct ResolvedMediaItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let streams: [ResolvedMediaStream]
    public let subtitles: [ResolvedMediaSubtitle]

    public func preferredStream(audioOnly: Bool) -> ResolvedMediaStream? {
        streams.first { $0.kind == (audioOnly ? .audio : .video) }
    }

    public init(id: UUID = UUID(), title: String, streams: [ResolvedMediaStream],
                subtitles: [ResolvedMediaSubtitle] = []) {
        self.id = id
        self.title = title
        self.streams = streams
        self.subtitles = subtitles
    }
}

public struct ResolvedMediaCollection: Equatable, Sendable {
    public let resolverID: String
    public let resolverName: String
    public let title: String?
    public let items: [ResolvedMediaItem]

    public init(resolverID: String, resolverName: String, title: String? = nil, items: [ResolvedMediaItem]) {
        self.resolverID = resolverID
        self.resolverName = resolverName
        self.title = title
        self.items = items
    }
}

public struct MediaResolverInput: Equatable, Sendable {
    public let url: URL
    public let preferAudioOnly: Bool

    public init(url: URL, preferAudioOnly: Bool = false) {
        self.url = url
        self.preferAudioOnly = preferAudioOnly
    }
}

public enum MediaResolverError: Error, LocalizedError, Equatable {
    case invalidURL
    case unsupportedScheme
    case noMatchingResolver
    case resolverNotFound(String)
    case missingRequiredSetting(resolver: String, field: String)
    case invalidManifest(String)
    case invalidScript(String)
    case scriptTimeout
    case scriptFailed(String)
    case emptyResult
    case unsupportedMediaFormat(String)
    case networkFailed(String)
    case responseTooLarge
    case downloadFailed(String)
    case hlsExportFailed(String)
    case keychainFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            String(localized: "请输入有效的 HTTP 或 HTTPS 链接。", bundle: voxlineLocalizationBundle)
        case .unsupportedScheme:
            String(localized: "仅支持 HTTP 与 HTTPS 协议链接。", bundle: voxlineLocalizationBundle)
        case .noMatchingResolver:
            String(localized: "没有匹配的媒体解析器，可检查链接或导入对应解析器。", bundle: voxlineLocalizationBundle)
        case .resolverNotFound(let id):
            String(localized: "找不到指定的媒体解析器：\(id)。", bundle: voxlineLocalizationBundle)
        case .missingRequiredSetting(let resolver, let field):
            String(localized: "解析器“\(resolver)”缺少必填配置：\(field)。", bundle: voxlineLocalizationBundle)
        case .invalidManifest(let detail):
            String(localized: "解析器声明无效：\(detail)", bundle: voxlineLocalizationBundle)
        case .invalidScript(let detail):
            String(localized: "解析器脚本无效：\(detail)", bundle: voxlineLocalizationBundle)
        case .scriptTimeout:
            String(localized: "媒体解析超时，请检查网络或解析器脚本。", bundle: voxlineLocalizationBundle)
        case .scriptFailed(let detail):
            String(localized: "解析失败：\(detail)", bundle: voxlineLocalizationBundle)
        case .emptyResult:
            String(localized: "解析器未返回可导入的音视频流。", bundle: voxlineLocalizationBundle)
        case .unsupportedMediaFormat(let format):
            String(localized: "当前不支持“\(format)”流格式，仅支持 MP4、MOV、M4V、M4A、MP3、WAV 与 HLS。", bundle: voxlineLocalizationBundle)
        case .networkFailed(let detail):
            String(localized: "网络请求失败：\(detail)", bundle: voxlineLocalizationBundle)
        case .responseTooLarge:
            String(localized: "解析器单次网络响应超出体积限制。", bundle: voxlineLocalizationBundle)
        case .downloadFailed(let detail):
            String(localized: "媒体下载失败：\(detail)", bundle: voxlineLocalizationBundle)
        case .hlsExportFailed(let detail):
            String(localized: "HLS 媒体转存失败：\(detail)", bundle: voxlineLocalizationBundle)
        case .keychainFailed(let code):
            String(localized: "解析器钥匙串读写失败（\(code)）。", bundle: voxlineLocalizationBundle)
        }
    }
}
