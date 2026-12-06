import Foundation

public enum SubtitleFileFormat: String, Sendable { case srt, vtt }

public struct SubtitleImportEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let startMilliseconds: Int64
    public let endMilliseconds: Int64
    public let text: String

    public init(id: UUID = UUID(), startMilliseconds: Int64, endMilliseconds: Int64, text: String) {
        self.id = id
        self.startMilliseconds = startMilliseconds
        self.endMilliseconds = endMilliseconds
        self.text = text
    }

    public func cue() throws -> SubtitleCue {
        try SubtitleCue(id: id, startMilliseconds: startMilliseconds, endMilliseconds: endMilliseconds, sourceText: text)
    }
}

public enum ImportedSubtitleOrigin: Codable, Equatable, Sendable {
    case file(name: String)
    case embedded(trackID: Int32, language: String?)
}

public struct SubtitleImportSelection: Sendable {
    public let entries: [SubtitleImportEntry]
    public let origin: ImportedSubtitleOrigin
    public init(entries: [SubtitleImportEntry], origin: ImportedSubtitleOrigin) {
        self.entries = entries; self.origin = origin
    }
}

public enum SubtitleImportError: LocalizedError, Equatable {
    case unsupportedEncoding, invalidRecord(Int), emptyFile, missingSource, replacementRequired

    public var errorDescription: String? {
        switch self {
        case .unsupportedEncoding: String(localized: "无法读取字幕编码，请使用 UTF-8 或 UTF-16。", bundle: voxlineLocalizationBundle)
        case .invalidRecord(let line): String(localized: "第 \(line) 行字幕的时间或内容无效。", bundle: voxlineLocalizationBundle)
        case .emptyFile: String(localized: "文件中没有可导入的字幕。", bundle: voxlineLocalizationBundle)
        case .missingSource: String(localized: "请先导入原文字幕。", bundle: voxlineLocalizationBundle)
        case .replacementRequired: String(localized: "当前已有字幕，请确认替换。", bundle: voxlineLocalizationBundle)
        }
    }
}

public enum SubtitleImporter {
    public static func decodeText(_ data: Data) throws -> String {
        let text: String?
        if data.starts(with: [0xff, 0xfe]) { text = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) }
        else if data.starts(with: [0xfe, 0xff]) { text = String(data: data.dropFirst(2), encoding: .utf16BigEndian) }
        else { text = String(data: data, encoding: .utf8) }
        guard let text else { throw SubtitleImportError.unsupportedEncoding }
        return text
    }

    public static func parse(_ data: Data, format: SubtitleFileFormat) throws -> [SubtitleImportEntry] {
        try parse(decodeText(data), format: format)
    }

    public static func parse(_ text: String, format: SubtitleFileFormat) throws -> [SubtitleImportEntry] {
        let utf8 = text.utf8
        var startIdx = text.startIndex
        var endIdx = text.endIndex
        // Strip leading/trailing UTF-8 BOM (EF BB BF) without grapheme decoding.
        while utf8.distance(from: startIdx, to: endIdx) >= 3,
              utf8[startIdx] == 0xEF,
              utf8[utf8.index(after: startIdx)] == 0xBB,
              utf8[utf8.index(startIdx, offsetBy: 2)] == 0xBF {
            startIdx = utf8.index(startIdx, offsetBy: 3)
        }
        while utf8.distance(from: startIdx, to: endIdx) >= 3 {
            let p3 = utf8.index(endIdx, offsetBy: -3)
            if utf8[p3] == 0xEF, utf8[utf8.index(after: p3)] == 0xBB, utf8[utf8.index(p3, offsetBy: 2)] == 0xBF {
                endIdx = p3
            } else { break }
        }
        let slice = text[startIdx..<endIdx]
        var entries: [SubtitleImportEntry] = []
        entries.reserveCapacity(max(16, utf8.count / 64))
        var block: [Substring] = []
        block.reserveCapacity(6)
        var blockStartLine = 1
        var previousStart = Int64.min
        var needsSort = false

        func flushBlock() throws {
            guard !block.isEmpty else { return }
            defer { block.removeAll(keepingCapacity: true) }
            let first = block[0]
            if format == .vtt, first.hasPrefix("WEBVTT") || first == "NOTE" || first.hasPrefix("NOTE ")
                || first.hasPrefix("NOTE\t") || first == "STYLE" || first == "REGION" {
                return
            }
            let timeIndex = containsArrow(first) ? 0 : 1
            guard block.indices.contains(timeIndex) else { throw SubtitleImportError.invalidRecord(blockStartLine) }
            guard let (start, end) = parseTimingLine(block[timeIndex]), end > start else {
                throw SubtitleImportError.invalidRecord(blockStartLine + timeIndex)
            }
            let bodyStart = timeIndex + 1
            let rawBody: String
            if bodyStart >= block.count {
                rawBody = ""
            } else if bodyStart == block.count - 1 {
                rawBody = String(block[bodyStart])
            } else {
                rawBody = block[bodyStart...].joined(separator: "\n")
            }
            let body = plainText(rawBody)
            guard !body.isEmpty else { throw SubtitleImportError.invalidRecord(blockStartLine + timeIndex + 1) }
            if start < previousStart { needsSort = true }
            previousStart = start
            entries.append(.init(startMilliseconds: start, endMilliseconds: end, text: body))
        }

        // Stream lines directly over UTF-8 without allocating a full [Substring] array.
        let sUTF8 = slice.utf8
        var lineStart = slice.startIndex
        var cursor = slice.startIndex
        var lineNumber = 1
        var checkedVTTHeader = (format != .vtt)

        func handleLine(_ line: Substring) throws {
            if !checkedVTTHeader {
                checkedVTTHeader = true
                guard line == "WEBVTT" || line.hasPrefix("WEBVTT ") || line.hasPrefix("WEBVTT\t") else {
                    throw SubtitleImportError.invalidRecord(1)
                }
            }
            if isBlankLine(line) {
                try flushBlock()
            } else {
                if block.isEmpty { blockStartLine = lineNumber }
                block.append(line)
            }
            lineNumber += 1
        }

        while cursor < slice.endIndex {
            let byte = sUTF8[cursor]
            if byte == 0x0A {
                try handleLine(slice[lineStart..<cursor])
                cursor = sUTF8.index(after: cursor)
                lineStart = cursor
            } else if byte == 0x0D {
                try handleLine(slice[lineStart..<cursor])
                let next = sUTF8.index(after: cursor)
                cursor = (next < slice.endIndex && sUTF8[next] == 0x0A) ? sUTF8.index(after: next) : next
                lineStart = cursor
            } else {
                cursor = sUTF8.index(after: cursor)
            }
        }
        try handleLine(slice[lineStart..<slice.endIndex])
        try flushBlock()
        guard !entries.isEmpty else { throw SubtitleImportError.emptyFile }
        // File numbering and ordering are presentation details; retain equal-start ordering.
        if needsSort { entries.sort { $0.startMilliseconds < $1.startMilliseconds } }
        return entries
    }

    @inline(__always)
    private static func isBlankLine(_ line: Substring) -> Bool {
        for b in line.utf8 {
            if b == 0x20 || b == 0x09 { continue }
            if b < 0x80 { return false }
            return line.allSatisfy({ $0.isWhitespace })
        }
        return true
    }

    @inline(__always)
    private static func containsArrow(_ line: Substring) -> Bool {
        let u = line.utf8
        var state = 0
        for b in u {
            if b == 0x2D { state = state < 2 ? state + 1 : 2 }
            else if b == 0x3E && state == 2 { return true }
            else { state = 0 }
        }
        return false
    }

    @inline(__always)
    private static func skipWhitespace(_ line: Substring, _ utf8: Substring.UTF8View, index i: inout String.Index, end: String.Index) {
        while i < end {
            let b = utf8[i]
            if b == 0x20 || b == 0x09 { i = utf8.index(after: i) }
            else if b < 0x80 { break }
            else if line[i].isWhitespace { i = line.index(after: i) }
            else { break }
        }
    }

    private static func parseTimingLine(_ line: Substring) -> (Int64, Int64)? {
        let utf8 = line.utf8
        let end = line.endIndex
        var i = line.startIndex
        skipWhitespace(line, utf8, index: &i, end: end)
        guard let start = parseTimestamp(utf8, index: &i, end: end) else { return nil }
        skipWhitespace(line, utf8, index: &i, end: end)
        guard i < end, utf8[i] == 0x2D else { return nil } // -
        i = utf8.index(after: i)
        guard i < end, utf8[i] == 0x2D else { return nil } // -
        i = utf8.index(after: i)
        guard i < end, utf8[i] == 0x3E else { return nil } // >
        i = utf8.index(after: i)
        skipWhitespace(line, utf8, index: &i, end: end)
        guard let finish = parseTimestamp(utf8, index: &i, end: end) else { return nil }
        if i < end {
            let b = utf8[i]
            if b != 0x20 && b != 0x09 && (b < 0x80 || !line[i].isWhitespace) { return nil }
        }
        return (start, finish)
    }

    private static func parseTimestamp(
        _ utf8: Substring.UTF8View,
        index i: inout String.Index,
        end: String.Index
    ) -> Int64? {
        func readDigits(maxCount: Int? = nil) -> (value: Int64, count: Int)? {
            var value: Int64 = 0
            var count = 0
            let limit = (Int64.max - 9) / 10
            while i < end {
                let b = utf8[i]
                guard b >= 0x30 && b <= 0x39 else { break }
                if let maxCount, count == maxCount { break }
                guard value <= limit else { return nil }
                value = value * 10 + Int64(b - 0x30)
                count += 1
                i = utf8.index(after: i)
            }
            return count > 0 ? (value, count) : nil
        }

        guard let first = readDigits(), i < end, utf8[i] == 0x3A else { return nil } // :
        i = utf8.index(after: i)
        guard let second = readDigits(), second.count == 2 else { return nil }

        let hour: Int64
        let minute: Int64
        let secondValue: Int64
        if i < end, utf8[i] == 0x3A { // HH:MM:SS
            i = utf8.index(after: i)
            guard let third = readDigits(), third.count == 2 else { return nil }
            hour = first.value
            minute = second.value
            secondValue = third.value
        } else { // MM:SS
            guard first.count == 2 else { return nil }
            hour = 0
            minute = first.value
            secondValue = second.value
        }
        guard minute < 60, secondValue < 60, i < end,
              utf8[i] == 0x2C || utf8[i] == 0x2E else { return nil } // , or .
        i = utf8.index(after: i)
        guard let frac = readDigits(), (1...3).contains(frac.count) else { return nil }
        let fraction: Int64 = switch frac.count {
        case 1: frac.value * 100
        case 2: frac.value * 10
        default: frac.value
        }
        guard hour >= 0, hour <= (Int64.max - 3_600_000) / 3_600_000 else { return nil }
        return hour * 3_600_000 + minute * 60_000 + secondValue * 1000 + fraction
    }

    // Fixed source-code patterns: compilation failure is a programming error, not invalid subtitle data.
    private static let presentationTags = try! NSRegularExpression(
        pattern: #"</?(?:b|i|u|font|c|v|lang|ruby|rt)(?:[.\s][^>]*)?>|<\d{2}:\d{2}(?::\d{2})?\.\d{3}>"#, options: .caseInsensitive)
    private static let characterReferences = try! NSRegularExpression(
        pattern: #"&(#(?:[xX][0-9a-fA-F]+|[0-9]+)|lt|gt|quot|apos|nbsp|amp);"#)
    private static let namedCharacters = ["lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "amp": "&"]

    public static func plainText(_ text: String) -> String {
        let hasTag = text.utf8.contains(0x3C) // <
        let hasEntity = text.utf8.contains(0x26) // &
        if !hasTag && !hasEntity {
            return trimWhitespaceAndNewlines(text)
        }
        let unstyledString: String
        if hasTag {
            unstyledString = presentationTags.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        } else {
            unstyledString = text
        }
        guard unstyledString.utf8.contains(0x26) else {
            return trimWhitespaceAndNewlines(unstyledString)
        }
        let unstyled = unstyledString as NSString
        var result = ""
        result.reserveCapacity(unstyledString.utf8.count)
        var cursor = 0
        for match in characterReferences.matches(in: unstyledString, range: NSRange(location: 0, length: unstyled.length)) {
            result += unstyled.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let reference = unstyled.substring(with: match.range(at: 1))
            if reference.hasPrefix("#") {
                let number = reference.dropFirst()
                let value = number.hasPrefix("x") || number.hasPrefix("X")
                    ? UInt32(number.dropFirst(), radix: 16) : UInt32(number)
                if let value, let scalar = UnicodeScalar(value) { result += String(scalar) }
                else { result += unstyled.substring(with: match.range) }
            } else { result += namedCharacters[reference] ?? unstyled.substring(with: match.range) }
            cursor = NSMaxRange(match.range)
        }
        result += unstyled.substring(from: cursor)
        return trimWhitespaceAndNewlines(result)
    }

    private static func trimWhitespaceAndNewlines(_ text: String) -> String {
        let utf8 = text.utf8
        var start = text.startIndex
        var end = text.endIndex
        while start < end {
            let b = utf8[start]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                start = utf8.index(after: start)
            } else if b < 0x80 {
                break
            } else if text[start].isWhitespace || text[start].isNewline {
                start = text.index(after: start)
            } else {
                break
            }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                end = prev
            } else if b < 0x80 {
                break
            } else {
                let cPrev = text.index(before: end)
                if text[cPrev].isWhitespace || text[cPrev].isNewline { end = cPrev } else { break }
            }
        }
        return start == text.startIndex && end == text.endIndex ? text : String(text[start..<end])
    }
}
