import Foundation

public struct SubtitleCue: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var startMilliseconds: Int64
    public var endMilliseconds: Int64
    public private(set) var sourceText: String
    public private(set) var sourceRevision: UInt64
    public var speaker: String?
    public var translation: CueTranslation

    public init(id: UUID, startMilliseconds: Int64, endMilliseconds: Int64, sourceText: String, speaker: String? = nil) throws {
        self.id = id
        self.startMilliseconds = startMilliseconds
        self.endMilliseconds = endMilliseconds
        self.sourceText = sourceText
        sourceRevision = 1
        let trimmedSpeaker = speaker?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.speaker = trimmedSpeaker?.isEmpty == true ? nil : trimmedSpeaker
        translation = .pending
        try validate()
    }

    @inline(__always)
    static func hasNonWhitespace(_ text: String) -> Bool {
        for b in text.utf8 {
            if b > 0x20 && b < 0x7F { return true }
            if b >= 0xE4 { return true } // CJK and other non-space BMP/SMP characters
            if b >= 0x80 { return text.contains(where: { !$0.isWhitespace }) }
        }
        return false
    }

    public mutating func replaceSourceText(with text: String) throws {
        guard Self.hasNonWhitespace(text) else {
            throw DomainValidationError.invalidCue(id)
        }
        guard text != sourceText else { return }
        let (revision, overflow) = sourceRevision.addingReportingOverflow(1)
        guard !overflow else { throw DomainValidationError.sourceRevisionOverflow(id) }
        sourceText = text
        sourceRevision = revision
    }

    public var hasTranslation: Bool {
        if case .succeeded(let text, _) = translation {
            return Self.hasNonWhitespace(text)
        }
        return false
    }

    public func validate() throws {
        guard startMilliseconds >= 0, endMilliseconds > startMilliseconds, sourceRevision > 0,
              Self.hasNonWhitespace(sourceText),
              speaker.map(Self.hasNonWhitespace) != false else {
            throw DomainValidationError.invalidCue(id)
        }
        try translation.validate(cueID: id, sourceRevision: sourceRevision)
    }

    public static func validateTimeline(_ cues: [SubtitleCue], within media: MediaIdentity?) throws {
        var identities = Set<UUID>()
        identities.reserveCapacity(cues.count)
        var previousStart: Int64 = 0
        for cue in cues {
            try cue.validate()
            guard identities.insert(cue.id).inserted else { throw DomainValidationError.duplicateCue(cue.id) }
            guard cue.startMilliseconds >= previousStart else {
                throw DomainValidationError.unorderedCue(cue.id)
            }
            if let media, cue.endMilliseconds > media.durationMilliseconds {
                throw DomainValidationError.cueOutsideMedia(cue.id)
            }
            previousStart = cue.startMilliseconds
        }
    }

    /// Export/edit boundaries clip a cue ending past the media, preserving its text and start.
    /// A cue starting outside the media, zero duration, duplicate ID or unordered start remains an error.
    public static func clampedToMedia(_ cues: [SubtitleCue], media: MediaIdentity?) throws -> [SubtitleCue] {
        guard let media else {
            try validateTimeline(cues, within: nil)
            return cues
        }
        let duration = media.durationMilliseconds
        let needsClamping = cues.contains { $0.endMilliseconds > duration && $0.startMilliseconds < duration }
        guard needsClamping else {
            try validateTimeline(cues, within: media)
            return cues
        }
        var result = cues
        for index in result.indices {
            if result[index].endMilliseconds > duration, result[index].startMilliseconds < duration {
                result[index].endMilliseconds = duration
            }
        }
        try validateTimeline(result, within: media)
        return result
    }
}

public enum CueTranslation: Codable, Equatable, Sendable {
    case pending
    case succeeded(text: String, sourceRevision: UInt64)
    case failed(reason: String)

    func validate(cueID: UUID, sourceRevision: UInt64) throws {
        switch self {
        case .pending: break
        case .succeeded(let text, let revision):
            guard text.contains(where: { !$0.isWhitespace }),
                  revision > 0, revision <= sourceRevision else {
                throw DomainValidationError.invalidTranslation(cueID)
            }
        case .failed(let reason):
            guard reason.contains(where: { !$0.isWhitespace }) else {
                throw DomainValidationError.invalidTranslation(cueID)
            }
        }
    }

}
