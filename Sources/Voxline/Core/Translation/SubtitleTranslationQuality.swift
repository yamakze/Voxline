import Foundation

public enum SubtitleQualityIssue: Equatable, Hashable, Sendable {
    case highReadingSpeed(columnsPerSecond: Double)
    case missingGlossaryTerm(source: String, expected: String)
    case untranslated
    case malformedOutput
    case missingNumber, repeatedLine

    public var summary: String {
        switch self {
        case .highReadingSpeed:
            String(localized: "译文相对时长偏长，建议精简表达。", bundle: voxlineLocalizationBundle)
        case .missingGlossaryTerm(let source, let expected):
            String(localized: "术语“\(source)”未按术语表译为“\(expected)”。", bundle: voxlineLocalizationBundle)
        case .untranslated:
            String(localized: "译文与原文相同，可能未翻译。", bundle: voxlineLocalizationBundle)
        case .missingNumber:
            String(localized: "请核对译文中的数字或百分比。", bundle: voxlineLocalizationBundle)
        case .repeatedLine:
            String(localized: "相邻原文不同，译文却完全相同。", bundle: voxlineLocalizationBundle)
        case .malformedOutput:
            String(localized: "译文包含疑似模型标签或格式残留。", bundle: voxlineLocalizationBundle)
        }
    }

    public var promptHint: String {
        switch self {
        case .highReadingSpeed(let rate):
            "Translation is too dense for its duration (\(Int(rate.rounded())) columns/sec); tighten phrasing without losing meaning."
        case .missingGlossaryTerm(let source, let expected):
            "Render glossary term '\(source)' as '\(expected)'."
        case .untranslated:
            "Translation duplicates source text; translate into targetLanguage."
        case .missingNumber:
            "Verify all numbers and percentages against the source, allowing equivalent local notation."
        case .repeatedLine:
            "Check whether repeating the preceding translation is justified."
        case .malformedOutput:
            "Remove stray markdown fences, reasoning tags, or JSON artifacts."
        }
    }
}

/// Zero-token deterministic QA over committed subtitle translations.
public struct SubtitleQualityInspector: Sendable {
    /// Visual-column budget per second (34 columns/s ≈ 17 CJK chars/s or 34 Latin chars/s).
    public static let maximumColumnsPerSecond = 34.0

    private let terms: [(entry: TranslationGlossaryEntry, pattern: NSRegularExpression?)]

    private let columnLimit: Double

    public init(glossary: [TranslationGlossaryEntry], targetLanguage: String? = nil) {
        let language = targetLanguage?.prefix(2).lowercased()
        columnLimit = ["zh", "ja", "ko"].contains(language ?? "") ? 24 : Self.maximumColumnsPerSecond
        terms = glossary.map { entry in
            let term = entry.source.trimmingCharacters(in: .whitespacesAndNewlines)
            let asciiWord = term.unicodeScalars.allSatisfy {
                $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "-" || $0 == "_")
            }
            guard asciiWord else { return (entry, nil) }
            // Only escaped literals occur between the fixed word boundaries.
            let literal = NSRegularExpression.escapedPattern(for: term)
            return (entry, try! NSRegularExpression(pattern: "\\b\(literal)\\b", options: .caseInsensitive))
        }
    }

    public func inspect(_ cue: SubtitleCue, previous: SubtitleCue? = nil) -> [SubtitleQualityIssue] {
        guard case .succeeded(let rawTranslation, _) = cue.translation else { return [] }
        let translation = rawTranslation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !translation.isEmpty else { return [] }
        var issues: [SubtitleQualityIssue] = []

        let source = cue.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let previous, previous.sourceText != source, translation.count >= 8,
           case .succeeded(let last, _) = previous.translation, last == translation {
            issues.append(.repeatedLine)
        }
        if source.contains(where: \.isNumber), !Self.numbers(source).isSubset(of: Self.numbers(translation)) {
            issues.append(.missingNumber)
        }
        if Self.hasMalformedArtifacts(translation) && !Self.hasMalformedArtifacts(source) {
            issues.append(.malformedOutput)
        }

        if Self.isLikelyUntranslated(source: source, translation: translation),
           !terms.contains(where: { $0.entry.source.caseInsensitiveCompare(source) == .orderedSame &&
               $0.entry.target.caseInsensitiveCompare(translation) == .orderedSame }) {
            issues.append(.untranslated)
        }

        let durationSeconds = max(0.8, Double(cue.endMilliseconds - cue.startMilliseconds) / 1000.0)
        let columnsPerSecond = Double(SubtitleSegmenter.visualWidth(translation)) / durationSeconds
        if columnsPerSecond > columnLimit {
            issues.append(.highReadingSpeed(columnsPerSecond: columnsPerSecond))
        }

        let normalized = terms.isEmpty ? "" : Self.normalizedTerm(translation)
        let range = NSRange(source.startIndex..., in: source)
        for (entry, pattern) in terms {
            if let pattern {
                guard pattern.firstMatch(in: source, range: range) != nil else { continue }
            } else if !source.localizedCaseInsensitiveContains(entry.source) { continue }
            if !normalized.contains(Self.normalizedTerm(entry.target)) {
                issues.append(.missingGlossaryTerm(source: entry.source, expected: entry.target))
            }
        }
        return issues
    }

    private static func normalizedTerm(_ text: String) -> String {
        text.lowercased().filter { !$0.isWhitespace && !"-‐‑–·".contains($0) }
    }

    private static func numbers(_ text: String) -> Set<String> {
        var mapped = [UInt8]()
        mapped.reserveCapacity(text.utf8.count)
        var hasDigit = false
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v >= 0x30 && v <= 0x39 {
                mapped.append(UInt8(v)); hasDigit = true
            } else if v >= 0xFF10 && v <= 0xFF19 {
                mapped.append(UInt8(v - 0xFF10 + 0x30)); hasDigit = true
            } else if v == 0x2C || v == 0xFF0C {
                mapped.append(0x2C) // ','
            } else if v == 0x2E || v == 0xFF0E {
                mapped.append(0x2E) // '.'
            } else if v == 0x25 || v == 0xFF05 {
                mapped.append(0x25) // '%'
            } else if v == 0x20 || v == 0x3000 {
                mapped.append(0x20) // ' '
            } else {
                mapped.append(0)
            }
        }
        guard hasDigit else { return [] }
        @inline(__always) func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
        var result = Set<String>()
        var token = [UInt8]()
        let n = mapped.count
        var i = 0
        while i < n {
            guard isDigit(mapped[i]) else { i += 1; continue }
            token.removeAll(keepingCapacity: true)
            while i < n {
                if isDigit(mapped[i]) {
                    token.append(mapped[i]); i += 1
                } else if mapped[i] == 0x2C, i + 3 < n,
                          isDigit(mapped[i + 1]), isDigit(mapped[i + 2]), isDigit(mapped[i + 3]),
                          (i + 4 == n || !isDigit(mapped[i + 4])) {
                    token.append(mapped[i + 1]); token.append(mapped[i + 2]); token.append(mapped[i + 3])
                    i += 4
                } else {
                    break
                }
            }
            if i + 1 < n && mapped[i] == 0x2E && isDigit(mapped[i + 1]) {
                token.append(0x2E); i += 1
                while i < n && isDigit(mapped[i]) { token.append(mapped[i]); i += 1 }
            }
            if i < n && mapped[i] == 0x25 {
                token.append(0x25); i += 1
            } else if i + 1 < n && mapped[i] == 0x20 && mapped[i + 1] == 0x25 {
                token.append(0x25); i += 2
            }
            result.insert(String(decoding: token, as: UTF8.self))
        }
        return result
    }

    private static func hasMalformedArtifacts(_ text: String) -> Bool {
        let lower = text.lowercased()
        return text.contains("```")
            || lower.contains("<think>") || lower.contains("</think>")
            || lower.contains("{\"translations\"")
    }

    private static func isLikelyUntranslated(source: String, translation: String) -> Bool {
        guard source.caseInsensitiveCompare(translation) == .orderedSame else { return false }
        if source.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }),
           source.first?.isUppercase == true { return false }
        let letterCount = source.unicodeScalars.count(where: { CharacterSet.letters.contains($0) })
        return letterCount >= 4
    }
}

/// Editorial checks stay separate from the translation hints sent to a service.
public enum ProofreadingIssue: Hashable, Sendable {
    case translation(SubtitleQualityIssue)
    case tooBrief, overlap, duplicate, denseSource

    public enum Category: Hashable, Sendable { case translation, timing, speed, repetition }

    public var category: Category {
        switch self {
        case .translation(.highReadingSpeed), .denseSource: .speed
        case .translation(.repeatedLine), .duplicate: .repetition
        case .translation: .translation
        case .tooBrief, .overlap: .timing
        }
    }

    public var summary: String {
        switch self {
        case .translation(let issue): issue.summary
        case .tooBrief: String(localized: "字幕显示不足半秒。", bundle: voxlineLocalizationBundle)
        case .overlap: String(localized: "与上一条字幕重叠。", bundle: voxlineLocalizationBundle)
        case .duplicate: String(localized: "相邻原文重复。", bundle: voxlineLocalizationBundle)
        case .denseSource: String(localized: "原文阅读速度过快。", bundle: voxlineLocalizationBundle)
        }
    }
}

public extension SubtitleQualityInspector {
    func review(_ cue: SubtitleCue, previous: SubtitleCue?) -> [ProofreadingIssue] {
        var issues = inspect(cue, previous: previous).map(ProofreadingIssue.translation)
        let duration = cue.endMilliseconds - cue.startMilliseconds
        let width = SubtitleSegmenter.visualWidth(cue.sourceText)
        if duration < 500 && width > 4 { issues.append(.tooBrief) }
        if Double(width) * 1000 > Self.maximumColumnsPerSecond * Double(max(duration, 500)) { issues.append(.denseSource) }
        if let previous {
            if previous.endMilliseconds > cue.startMilliseconds { issues.append(.overlap) }
            if width >= 6 && cue.sourceText == previous.sourceText { issues.append(.duplicate) }
        }
        return issues
    }
}
