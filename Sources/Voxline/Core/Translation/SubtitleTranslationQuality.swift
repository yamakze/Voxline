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

    private static let groupingSeparator = try! NSRegularExpression(pattern: #"(?<=\d),(?=\d{3}(?!\d))"#)

    private static func numbers(_ text: String) -> Set<String> {
        let folded = text.folding(options: .widthInsensitive, locale: nil)
            .replacingOccurrences(of: " %", with: "%")
        let normalized = groupingSeparator.stringByReplacingMatches(in: folded,
            range: NSRange(folded.startIndex..., in: folded), withTemplate: "")
        return Set(normalized.matches(of: /[0-9]+(?:[.][0-9]+)?%?/).map { String($0.output) })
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
