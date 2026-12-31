import Foundation

public extension TaskMediaItem {
    /// Commit an editable timeline without rewriting recognition or translation history.
    mutating func replaceSubtitles(_ replacement: [SubtitleCue], comparedTo original: [SubtitleCue]) throws {
        guard cues == original else { throw CheckpointError.editedCue }
        let sorted = replacement.sorted { $0.startMilliseconds < $1.startMilliseconds }
        let validated = try SubtitleCue.clampedToMedia(sorted, media: media)
        cues = validated
        updateProofreadingStatus()
    }

    mutating func setSubtitleTiming(comparedTo original: SubtitleCue, startMilliseconds: Int64, endMilliseconds: Int64) throws {
        guard let index = cues.firstIndex(where: { $0.id == original.id }), cues[index] == original else {
            throw CheckpointError.editedCue
        }
        var replacement = cues
        replacement[index].startMilliseconds = startMilliseconds
        replacement[index].endMilliseconds = endMilliseconds
        try replaceSubtitles(replacement, comparedTo: cues)
    }

    mutating func insertSubtitle(_ cue: SubtitleCue) throws {
        var replacement = cues
        let index = replacement.firstIndex { $0.startMilliseconds >= cue.startMilliseconds } ?? replacement.endIndex
        replacement.insert(cue, at: index)
        try replaceSubtitles(replacement, comparedTo: cues)
    }

    mutating func deleteSubtitles(comparedTo originals: [SubtitleCue]) throws {
        guard !originals.isEmpty else { throw CheckpointError.editedCue }
        try replaceSelection(originals, with: [])
    }

    mutating func replaceSelection(_ originals: [SubtitleCue], with replacement: [SubtitleCue]) throws {
        let ids = Set(originals.map(\.id))
        guard ids.count == originals.count, cues.filter({ ids.contains($0.id) }) == originals else {
            throw CheckpointError.editedCue
        }
        try replaceSubtitles(cues.filter { !ids.contains($0.id) } + replacement, comparedTo: cues)
    }

    mutating func splitSubtitle(comparedTo original: SubtitleCue, atMilliseconds: Int64,
                                firstSourceText: String, secondSourceText: String,
                                firstTranslationText: String, secondTranslationText: String) throws {
        guard let index = cues.firstIndex(where: { $0.id == original.id }), cues[index] == original else {
            throw CheckpointError.editedCue
        }
        guard atMilliseconds > original.startMilliseconds, atMilliseconds < original.endMilliseconds else {
            throw DomainValidationError.invalidCue(original.id)
        }
        var first = try SubtitleCue(id: UUID(), startMilliseconds: original.startMilliseconds,
            endMilliseconds: atMilliseconds, sourceText: firstSourceText, speaker: original.speaker)
        var second = try SubtitleCue(id: UUID(), startMilliseconds: atMilliseconds,
            endMilliseconds: original.endMilliseconds, sourceText: secondSourceText, speaker: original.speaker)
        if !firstTranslationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            first.translation = .succeeded(text: firstTranslationText, sourceRevision: first.sourceRevision)
        }
        if !secondTranslationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            second.translation = .succeeded(text: secondTranslationText, sourceRevision: second.sourceRevision)
        }
        var replacement = cues
        replacement.replaceSubrange(index...index, with: [first, second])
        try replaceSubtitles(replacement, comparedTo: cues)
    }

    mutating func mergeSubtitles(comparedTo originals: [SubtitleCue], sourceText: String, translationText: String) throws {
        guard originals.count >= 2 else { throw SubtitleEditingError.nonAdjacentSelection }
        guard let index = cues.firstIndex(where: { $0.id == originals[0].id }) else { throw CheckpointError.editedCue }
        guard index + originals.count <= cues.count,
              Array(cues[index..<(index + originals.count)]).map(\.id) == originals.map(\.id) else {
            throw SubtitleEditingError.nonAdjacentSelection
        }
        guard Array(cues[index..<(index + originals.count)]) == originals else { throw CheckpointError.editedCue }
        let speakers = Set(originals.compactMap(\.speaker))
        let sharedSpeaker = speakers.count == 1 && originals.allSatisfy { $0.speaker != nil } ? speakers.first : nil
        var merged = try SubtitleCue(id: UUID(), startMilliseconds: originals[0].startMilliseconds,
            endMilliseconds: originals.reduce(originals[0].endMilliseconds) { max($0, $1.endMilliseconds) },
            sourceText: sourceText, speaker: sharedSpeaker)
        if !translationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            merged.translation = .succeeded(text: translationText, sourceRevision: merged.sourceRevision)
        }
        var replacement = cues
        replacement.replaceSubrange(index..<(index + originals.count), with: [merged])
        try replaceSubtitles(replacement, comparedTo: cues)
    }
}

public enum SubtitleEditingError: Error, LocalizedError {
    case nonAdjacentSelection
    public var errorDescription: String? {
        String(localized: "请选择相邻字幕合并。", bundle: voxlineLocalizationBundle)
    }
}

extension SubtitleCue {
    func editing(sourceText: String, translationText: String) throws -> SubtitleCue {
        var edited = self
        try edited.replaceSourceText(with: sourceText)
        let previousTranslation: String
        if case .succeeded(let text, _) = translation { previousTranslation = text }
        else { previousTranslation = "" }
        if translationText != previousTranslation {
            edited.translation = translationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? .pending : .succeeded(text: translationText, sourceRevision: edited.sourceRevision)
        }
        try edited.validate()
        return edited
    }
}

public struct SubtitleReplacement: Sendable {
    public let original: SubtitleCue
    public let updated: SubtitleCue
    public let count: Int

    @concurrent
    public static func matches(in cues: [SubtitleCue], selection: Set<UUID> = [], query: String, replacement: String,
                               kind: SRTOutputKind, caseSensitive: Bool) async throws -> [SubtitleReplacement] {
        guard !query.isEmpty else { return [] }
        let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        return try cues.compactMap { cue in
            try Task.checkCancellation()
            guard selection.isEmpty || selection.contains(cue.id) else { return nil }
            var count = 0
            func replace(_ text: String) -> String {
                var start = text.startIndex
                var output = ""
                while let range = text.range(of: query, options: options, range: start..<text.endIndex) {
                    output += text[start..<range.lowerBound] + replacement
                    start = range.upperBound
                    count += 1
                }
                return output + text[start...]
            }
            let source = kind == .translation ? cue.sourceText : replace(cue.sourceText)
            var translation = ""
            if case .succeeded(let value, _) = cue.translation {
                translation = kind == .source ? value : replace(value)
            }
            guard count > 0 else { return nil }
            let updated = try cue.editing(sourceText: source, translationText: translation)
            return updated == cue ? nil : SubtitleReplacement(original: cue, updated: updated, count: count)
        }
    }
}
