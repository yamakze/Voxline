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
        appendSRTTimestamp(milliseconds, to: &bytes)
        return String(decoding: bytes, as: UTF8.self)
    }

    @inline(__always)
    private static func appendUnsigned(_ value: Int64, to bytes: inout [UInt8]) {
        if value < 10 {
            bytes.append(0x30 &+ UInt8(value))
            return
        }
        var digits: [UInt8] = []
        digits.reserveCapacity(20)
        var v = value
        while v > 0 {
            digits.append(0x30 &+ UInt8(v % 10))
            v /= 10
        }
        for b in digits.reversed() { bytes.append(b) }
    }

    @inline(__always)
    private static func appendTwoDigits(_ value: Int64, to bytes: inout [UInt8]) {
        bytes.append(0x30 &+ UInt8(value / 10))
        bytes.append(0x30 &+ UInt8(value % 10))
    }

    @inline(__always)
    private static func appendSRTTimestamp(_ milliseconds: Int64, to bytes: inout [UInt8]) {
        let totalSeconds = milliseconds / 1000
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        let millis = milliseconds % 1000
        if hours < 100 {
            appendTwoDigits(hours, to: &bytes)
        } else {
            appendUnsigned(hours, to: &bytes)
        }
        bytes.append(0x3A) // :
        appendTwoDigits(minutes, to: &bytes)
        bytes.append(0x3A) // :
        appendTwoDigits(seconds, to: &bytes)
        bytes.append(0x2C) // ,
        bytes.append(0x30 &+ UInt8(millis / 100))
        bytes.append(0x30 &+ UInt8((millis / 10) % 10))
        bytes.append(0x30 &+ UInt8(millis % 10))
    }

    private static let arrowBytes: [UInt8] = [0x20, 0x2D, 0x2D, 0x3E, 0x20] // " --> "

    public static func generate(cues: [SubtitleCue], kind: SRTOutputKind, media: MediaIdentity? = nil, format: SubtitleFormat = .srt) throws -> String {
        try Task.checkCancellation()
        guard !cues.isEmpty else { throw SubtitleExportError.emptyCues }
        let cues = try SubtitleCue.clampedToMedia(cues, media: media)
        if kind != .source {
            var missingCount = 0
            for cue in cues where !cue.hasTranslation { missingCount += 1 }
            guard missingCount == 0 else { throw SubtitleExportError.incompleteTranslations(missingCount) }
        }

        if format != .srt {
            var result = format == .vtt ? "WEBVTT\n\n" : ""
            for cue in cues {
                try Task.checkCancellation()
                let body = try subtitleText(for: cue, kind: kind)
                if format == .txt { result += body + "\n"; continue }
                let start = formatSRTTimestamp(milliseconds: cue.startMilliseconds).replacingOccurrences(of: ",", with: ".")
                let escaped = body.replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                if format == .vtt {
                    let end = formatSRTTimestamp(milliseconds: cue.endMilliseconds).replacingOccurrences(of: ",", with: ".")
                    result += "\(start) --> \(end)\n\(escaped)\n\n"
                } else {
                    let lines = escaped.replacingOccurrences(of: "\n", with: "  \n")
                    result += "**\(start)**  \n\(lines)\n\n"
                }
            }
            return result
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(cues.count * 96)
        for (index, cue) in cues.enumerated() {
            if index & 63 == 0 { try Task.checkCancellation() }
            if index > 0 { bytes.append(0x0A) }
            appendUnsigned(Int64(index + 1), to: &bytes)
            bytes.append(0x0A)
            appendSRTTimestamp(cue.startMilliseconds, to: &bytes)
            bytes.append(contentsOf: arrowBytes)
            appendSRTTimestamp(cue.endMilliseconds, to: &bytes)
            bytes.append(0x0A)
            try appendSubtitleText(for: cue, kind: kind, to: &bytes)
            bytes.append(0x0A)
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
        if FileManager.default.fileExists(atPath: fileURL.path), !allowOverwrite {
            throw SubtitleExportError.fileAlreadyExists
        }
        let data = Data(content.utf8)
        try Task.checkCancellation()
        do { try data.write(to: fileURL, options: allowOverwrite ? .atomic : .withoutOverwriting) }
        catch { throw SubtitleExportError.writeFailed(error.localizedDescription) }
    }
}
