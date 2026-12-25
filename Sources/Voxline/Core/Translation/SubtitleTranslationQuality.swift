import Foundation

public enum SubtitleQualityIssue: Equatable, Hashable, Sendable {
    case highReadingSpeed(columnsPerSecond: Double)
    case missingGlossaryTerm(source: String, expected: String)
    case untranslated
    case malformedOutput

    public var summary: String {
        switch self {
        case .highReadingSpeed:
            String(localized: "译文相对时长偏长，建议精简表达。", bundle: voxlineLocalizationBundle)
        case .missingGlossaryTerm(let source, let expected):
            String(localized: "术语“\(source)”未按术语表译为“\(expected)”。", bundle: voxlineLocalizationBundle)
        case .untranslated:
            String(localized: "译文与原文相同，可能未翻译。", bundle: voxlineLocalizationBundle)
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

    public init(glossary: [TranslationGlossaryEntry]) {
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

    public func inspect(_ cue: SubtitleCue) -> [SubtitleQualityIssue] {
        guard case .succeeded(let rawTranslation, _) = cue.translation else { return [] }
        let translation = rawTranslation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !translation.isEmpty else { return [] }
        var issues: [SubtitleQualityIssue] = []

        if Self.hasMalformedArtifacts(translation) {
            issues.append(.malformedOutput)
        }

        let source = cue.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isLikelyUntranslated(source: source, translation: translation) {
            issues.append(.untranslated)
        }

        let durationSeconds = max(0.8, Double(cue.endMilliseconds - cue.startMilliseconds) / 1000.0)
        let columnsPerSecond = Double(SubtitleSegmenter.visualWidth(translation)) / durationSeconds
        if columnsPerSecond > Self.maximumColumnsPerSecond {
            issues.append(.highReadingSpeed(columnsPerSecond: columnsPerSecond))
        }

        let range = NSRange(source.startIndex..., in: source)
        for (entry, pattern) in terms {
            if let pattern {
                guard pattern.firstMatch(in: source, range: range) != nil else { continue }
            } else if !source.localizedCaseInsensitiveContains(entry.source) { continue }
            if !translation.localizedCaseInsensitiveContains(entry.target) {
                issues.append(.missingGlossaryTerm(source: entry.source, expected: entry.target))
            }
        }
        return issues
    }

    private static func hasMalformedArtifacts(_ text: String) -> Bool {
        let lower = text.lowercased()
        return text.contains("```")
            || lower.contains("<think>") || lower.contains("</think>")
            || lower.contains("{\"translations\"")
    }

    private static func isLikelyUntranslated(source: String, translation: String) -> Bool {
        guard source.caseInsensitiveCompare(translation) == .orderedSame else { return false }
        let letterCount = source.unicodeScalars.count(where: { CharacterSet.letters.contains($0) })
        return letterCount >= 4
    }
}
