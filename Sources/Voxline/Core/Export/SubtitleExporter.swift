import Foundation

public enum SubtitleExportError: LocalizedError, Equatable {
    case emptyCues
    case incompleteTranslations(Int)
    case invalidFileName
    case writeFailed(String)
    case fileAlreadyExists

    public var errorDescription: String? {
        switch self {
        case .emptyCues: String(localized: "当前媒体没有字幕，无法导出。", bundle: voxlineLocalizationBundle)
        case .incompleteTranslations(let count): String(localized: "有 \(count) 条字幕缺少有效译文。请完成翻译或校对后导出，或选择原文字幕。", bundle: voxlineLocalizationBundle)
        case .invalidFileName: String(localized: "请检查字幕文件名及扩展名。", bundle: voxlineLocalizationBundle)
        case .writeFailed(let reason): String(localized: "导出失败：\(reason)", bundle: voxlineLocalizationBundle)
        case .fileAlreadyExists: String(localized: "目标文件已存在。", bundle: voxlineLocalizationBundle)
        }
    }
}

public enum SubtitleFormat: String, CaseIterable, Sendable {
    case srt, vtt, txt, md
}

public enum SubtitleExporter {
    public static func formatSRTTimestamp(milliseconds: Int64) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(12)
        appendTimestamp(milliseconds, to: &bytes, format: .srt)
        return String(decoding: bytes, as: UTF8.self)
    }

    @inline(__always)
    private static func appendTwoDigits(_ value: Int64, to bytes: inout [UInt8]) {
        bytes.append(0x30 &+ UInt8(value / 10))
        bytes.append(0x30 &+ UInt8(value % 10))
    }

    @inline(__always)
    private static func appendTimestamp(_ milliseconds: Int64, to bytes: inout [UInt8], format: SubtitleFormat) {
        let totalSeconds = milliseconds / 1000
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        let millis = milliseconds % 1000
        if hours < 100 {
            appendTwoDigits(hours, to: &bytes)
        } else {
            bytes.append(contentsOf: String(hours).utf8)
        }
        bytes.append(0x3A) // :
        appendTwoDigits(minutes, to: &bytes)
        bytes.append(0x3A) // :
        appendTwoDigits(seconds, to: &bytes)
        bytes.append(format == .srt ? UInt8(ascii: ",") : UInt8(ascii: "."))
        bytes.append(0x30 &+ UInt8(millis / 100))
        bytes.append(0x30 &+ UInt8((millis / 10) % 10))
        bytes.append(0x30 &+ UInt8(millis % 10))
    }

    public static func generate(cues: [SubtitleCue], kind: SRTOutputKind, media: MediaIdentity? = nil, format: SubtitleFormat = .srt) throws -> String {
        try Task.checkCancellation()
        guard !cues.isEmpty else { throw SubtitleExportError.emptyCues }
        let cues = try SubtitleCue.clampedToMedia(cues, media: media)
        if kind != .source {
            let missingCount = cues.count { !$0.hasTranslation }
            guard missingCount == 0 else { throw SubtitleExportError.incompleteTranslations(missingCount) }
        }

        var bytes = Array((format == .vtt ? "WEBVTT\n\n" : "").utf8)
        bytes.reserveCapacity(cues.count * 96)
        for (index, cue) in cues.enumerated() {
            if index & 63 == 0 { try Task.checkCancellation() }
            if format == .srt {
                if index > 0 { bytes.append(10) }
                bytes.append(contentsOf: String(index + 1).utf8)
                bytes.append(10)
            }
            if format == .srt || format == .vtt {
                appendTimestamp(cue.startMilliseconds, to: &bytes, format: format)
                bytes.append(contentsOf: " --> ".utf8)
                appendTimestamp(cue.endMilliseconds, to: &bytes, format: format)
                bytes.append(10)
            }
            switch format {
            case .srt, .txt:
                try appendSubtitleText(for: cue, kind: kind, to: &bytes)
            case .vtt:
                let body = try subtitleText(for: cue, kind: kind).replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                bytes.append(contentsOf: body.utf8)
                bytes.append(10)
            case .md:
                // Indented code preserves literal Markdown, including image links and inline HTML.
                bytes.append(contentsOf: "**".utf8)
                appendTimestamp(cue.startMilliseconds, to: &bytes, format: .md)
                bytes.append(contentsOf: "**\n\n    ".utf8)
                bytes.append(contentsOf: try subtitleText(for: cue, kind: kind).replacingOccurrences(of: "\n", with: "\n    ").utf8)
                bytes.append(10)
            }
            bytes.append(10)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// One text projection serves standalone SRT and embedded subtitle samples.
    public static func subtitleText(for cue: SubtitleCue, kind: SRTOutputKind) throws -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(cue.sourceText.utf8.count * 2 + 8)
        try appendSubtitleText(for: cue, kind: kind, to: &bytes)
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func appendSubtitleText(for cue: SubtitleCue, kind: SRTOutputKind, to bytes: inout [UInt8]) throws {
        if kind != .source, !cue.hasTranslation { throw SubtitleExportError.incompleteTranslations(1) }
        if kind != .translation { appendBodyLines(cue.sourceText, to: &bytes) }
        if kind != .source, case .succeeded(let translation, _) = cue.translation {
            if kind == .bilingual { bytes.append(0x0A) }
            appendBodyLines(translation, to: &bytes)
        }
    }

    private static func appendBodyLines(_ text: String, to bytes: inout [UInt8]) {
        let utf8 = text.utf8
        // In UTF-8, Unicode newlines are 0x0A..0x0D, U+0085 (C2 85), and U+2028/U+2029 (E2 80 A8/A9).
        var hasNewline = false
        var prev: UInt8 = 0
        var prev2: UInt8 = 0
        for b in utf8 {
            if b <= 0x0D && b >= 0x0A { hasNewline = true; break }
            if prev == 0xC2 && b == 0x85 { hasNewline = true; break }
            if prev2 == 0xE2 && prev == 0x80 && (b == 0xA8 || b == 0xA9) { hasNewline = true; break }
            prev2 = prev
            prev = b
        }
        if !hasNewline {
            bytes.append(contentsOf: utf8)
            return
        }
        var wroteAny = false
        for line in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            guard line.contains(where: { !$0.isWhitespace }) else { continue }
            if wroteAny { bytes.append(0x0A) }
            bytes.append(contentsOf: line.utf8)
            wroteAny = true
        }
    }

    public static func suggestedFileName(mediaTitle: String, kind: SRTOutputKind, format: SubtitleFormat = .srt) -> String {
        let safe = mediaTitle.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: "\\", with: "-")
        let base = (safe as NSString).deletingPathExtension
        return "\(base).\(kind.rawValue).\(format.rawValue)"
    }

    public static func validateFileName(_ name: String, format: SubtitleFormat = .srt) throws {
        guard !name.contains("/"), !name.contains("\\"), !name.contains("\0"),
              (name as NSString).pathExtension.lowercased() == format.rawValue,
              !(name as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SubtitleExportError.invalidFileName
        }
    }

    @concurrent
    public static func export(cues: [SubtitleCue], kind: SRTOutputKind, to fileURL: URL,
                              media: MediaIdentity? = nil, allowOverwrite: Bool = false, format: SubtitleFormat = .srt) async throws {
        try Task.checkCancellation()
        try validateFileName(fileURL.lastPathComponent, format: format)
        let content = try generate(cues: cues, kind: kind, media: media, format: format)
        let data = Data(content.utf8)
        try Task.checkCancellation()
        do { try data.write(to: fileURL, options: allowOverwrite ? .atomic : .withoutOverwriting) }
        catch CocoaError.fileWriteFileExists { throw SubtitleExportError.fileAlreadyExists }
        catch { throw SubtitleExportError.writeFailed(error.localizedDescription) }
    }

    @concurrent
    public static func export(items: [TaskMediaItem], kind: SRTOutputKind, format: SubtitleFormat, into folder: URL,
                              progress: @MainActor @Sendable (Int) -> Void) async throws {
        var suffixes: [String: Int] = [:]
        for (index, item) in items.enumerated() {
            let name = suggestedFileName(mediaTitle: item.media?.fileName ?? item.title, kind: kind, format: format)
            let base = (name as NSString).deletingPathExtension
            var number = suffixes[name, default: 0]
            var url: URL
            repeat {
                try Task.checkCancellation()
                number += 1
                url = folder.appendingPathComponent(number == 1 ? name : "\(base) (\(number)).\(format.rawValue)")
            } while FileManager.default.fileExists(atPath: url.path)
            suffixes[name] = number
            try await export(cues: item.cues, kind: kind, to: url, media: item.media, format: format)
            await progress(index + 1)
        }
    }
}
