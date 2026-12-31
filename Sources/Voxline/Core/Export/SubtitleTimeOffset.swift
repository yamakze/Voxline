import Foundation

public enum SubtitleTimeOffset {
    public static func milliseconds(from seconds: Double) throws -> Int64 {
        let value = (seconds * 1000).rounded()
        guard value.isFinite, value >= Double(Int64.min), value < Double(Int64.max) else {
            throw SubtitleTimeOffsetError.invalidOffset
        }
        return Int64(value)
    }

    public static func calibrated(_ cues: [SubtitleCue], source: ClosedRange<Int64>, target: ClosedRange<Int64>,
                                  withinDuration duration: Int64?) throws -> [SubtitleCue] {
        guard source.lowerBound >= 0, target.lowerBound >= 0, source.upperBound > source.lowerBound,
              target.upperBound > target.lowerBound, duration.map({ target.upperBound <= $0 }) ?? true else {
            throw SubtitleTimeOffsetError.invalidOffset
        }
        let scale = Double(target.upperBound - target.lowerBound) / Double(source.upperBound - source.lowerBound)
        func mapped(_ value: Int64) throws -> Int64 {
            let time = Double(target.lowerBound) + Double(value - source.lowerBound) * scale
            guard let result = Int64(exactly: time.rounded()) else { throw SubtitleTimeOffsetError.invalidOffset }
            return result
        }
        return try transformed(cues, duration: duration, map: mapped)
    }

    /// Validate the entire shifted timeline before replacing any editable cue.
    public static func shifted(_ cues: [SubtitleCue], by milliseconds: Int64,
                               withinDuration duration: Int64?) throws -> [SubtitleCue] {
        try transformed(cues, duration: duration) { value in
            let (result, overflow) = value.addingReportingOverflow(milliseconds)
            guard !overflow else { throw SubtitleTimeOffsetError.invalidOffset }
            return result
        }
    }

    private static func transformed(_ cues: [SubtitleCue], duration: Int64?, map: (Int64) throws -> Int64) throws -> [SubtitleCue] {
        var shifted = cues
        for index in shifted.indices {
            let start = try map(shifted[index].startMilliseconds)
            let end = try map(shifted[index].endMilliseconds)
            guard start >= 0 else { throw SubtitleTimeOffsetError.negativeTime }
            shifted[index].startMilliseconds = start
            shifted[index].endMilliseconds = end
            if let duration, end > duration { throw DomainValidationError.cueOutsideMedia(shifted[index].id) }
        }
        try SubtitleCue.validateTimeline(shifted, within: nil)
        return shifted
    }
}

public enum SubtitleTimeOffsetError: Error, LocalizedError, Equatable {
    case invalidOffset, negativeTime
    public var errorDescription: String? {
        switch self {
        case .invalidOffset: String(localized: "偏移时间无效或超出可表示范围。", bundle: voxlineLocalizationBundle)
        case .negativeTime: String(localized: "偏移后部分字幕开始时间小于 0 秒。", bundle: voxlineLocalizationBundle)
        }
    }
}
