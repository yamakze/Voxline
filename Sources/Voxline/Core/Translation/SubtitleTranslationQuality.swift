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
public enum SubtitleQualityInspector {
    /// Visual-column budget per second (34 columns/s ≈ 17 CJK chars/s or 34 Latin chars/s).
    public static let maximumColumnsPerSecond = 34.0

    public static func inspect(cues: [SubtitleCue], brief: TranslationBrief?) -> [UUID: [SubtitleQualityIssue]] {
        let glossary = brief?.glossary ?? []
        var flagged: [UUID: [SubtitleQualityIssue]] = [:]
        for cue in cues {
            let issues = inspect(cue: cue, glossary: glossary)
            if !issues.isEmpty { flagged[cue.id] = issues }
        }
        return flagged
    }

    public static func inspect(cue: SubtitleCue, glossary: [TranslationGlossaryEntry]) -> [SubtitleQualityIssue] {
        guard case .succeeded(let rawTranslation, _) = cue.translation else { return [] }
        let translation = rawTranslation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !translation.isEmpty else { return [] }
        var issues: [SubtitleQualityIssue] = []

        if hasMalformedArtifacts(translation) {
            issues.append(.malformedOutput)
        }

        let source = cue.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        if isLikelyUntranslated(source: source, translation: translation) {
            issues.append(.untranslated)
        }

        let durationSeconds = max(0.8, Double(cue.endMilliseconds - cue.startMilliseconds) / 1000.0)
        let columnsPerSecond = Double(SubtitleSegmenter.visualWidth(translation)) / durationSeconds
        if columnsPerSecond > maximumColumnsPerSecond {
            issues.append(.highReadingSpeed(columnsPerSecond: columnsPerSecond))
        }

        for entry in glossary where containsTerm(entry.source, in: source) {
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

    private static func containsTerm(_ term: String, in text: String) -> Bool {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let asciiWord = trimmed.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "-" || $0 == "_") }
        if !asciiWord {
            return text.localizedCaseInsensitiveContains(trimmed)
        }
        let escaped = NSRegularExpression.escapedPattern(for: trimmed)
        guard let regex = try? NSRegularExpression(pattern: "\\b\(escaped)\\b", options: [.caseInsensitive]) else {
            return text.localizedCaseInsensitiveContains(trimmed)
        }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}
