import Foundation

public struct SubtitleDisplayInterval: Equatable, Sendable {
    public let startMilliseconds: Int64
    public let endMilliseconds: Int64
    public let cueIndices: [Int]
}

/// A sweep built once per edited snapshot. Queries never scan the subtitle document.
public struct SubtitleTimeline: Sendable {
    public let intervals: [SubtitleDisplayInterval]

    public init(cues: [SubtitleCue]) {
        self.init(ranges: cues.map { ($0.startMilliseconds, $0.endMilliseconds) })
    }

    public init(ranges: [(start: Int64, end: Int64)]) {
        guard !ranges.isEmpty else { intervals = []; return }
        // Fast path for non-overlapping sorted timelines (the common ASR case): O(n) without sorting.
        var lastEnd = Int64.min
        var nonOverlapping = true
        for range in ranges where range.end > range.start {
            if range.start < lastEnd { nonOverlapping = false; break }
            lastEnd = range.end
        }
        if nonOverlapping {
            var direct: [SubtitleDisplayInterval] = []
            direct.reserveCapacity(ranges.count)
            for (index, range) in ranges.enumerated() where range.end > range.start {
                direct.append(.init(startMilliseconds: range.start, endMilliseconds: range.end, cueIndices: [index]))
            }
            intervals = direct
            return
        }
        var endpoints: [(time: Int64, tagged: Int)] = []
        endpoints.reserveCapacity(ranges.count * 2)
        // Negative tagged index (~index) represents an end event; non-negative represents a start event.
        for (index, range) in ranges.enumerated() where range.end > range.start {
            endpoints.append((range.start, index))
            endpoints.append((range.end, ~index))
        }
        guard !endpoints.isEmpty else { intervals = []; return }
        endpoints.sort { $0.time != $1.time ? $0.time < $1.time : $0.tagged < $1.tagged }

        var active: [Int] = []
        active.reserveCapacity(4)
        var result: [SubtitleDisplayInterval] = []
        result.reserveCapacity(ranges.count)

        var cursor = 0
        let count = endpoints.count
        while cursor < count {
            let time = endpoints[cursor].time
            repeat {
                let tagged = endpoints[cursor].tagged
                if tagged < 0 {
                    let target = ~tagged
                    if active.count == 1 && active[0] == target {
                        active.removeLast()
                    } else {
                        var lo = 0, hi = active.count
                        while lo < hi {
                            let mid = (lo + hi) >> 1
                            if active[mid] < target { lo = mid + 1 } else { hi = mid }
                        }
                        if lo < active.count && active[lo] == target { active.remove(at: lo) }
                    }
                } else {
                    if active.isEmpty || active[active.count - 1] < tagged {
                        active.append(tagged)
                    } else {
                        var lo = 0, hi = active.count
                        while lo < hi {
                            let mid = (lo + hi) >> 1
                            if active[mid] < tagged { lo = mid + 1 } else { hi = mid }
                        }
                        if lo == active.count || active[lo] != tagged { active.insert(tagged, at: lo) }
                    }
                }
                cursor += 1
            } while cursor < count && endpoints[cursor].time == time

            if cursor < count, !active.isEmpty {
                result.append(.init(startMilliseconds: time, endMilliseconds: endpoints[cursor].time, cueIndices: active))
            }
        }
        intervals = result
    }

    public func interval(atMilliseconds time: Int64) -> SubtitleDisplayInterval? {
        var lower = 0, upper = intervals.count
        while lower < upper {
            let middle = (lower + upper) >> 1
            if intervals[middle].startMilliseconds <= time { lower = middle + 1 } else { upper = middle }
        }
        guard lower > 0, time < intervals[lower - 1].endMilliseconds else { return nil }
        return intervals[lower - 1]
    }

    /// Start at the first interval still visible at or after the requested time.
    public func intervals(fromMilliseconds start: Int64) -> ArraySlice<SubtitleDisplayInterval> {
        var lower = 0, upper = intervals.count
        while lower < upper {
            let middle = (lower + upper) >> 1
            if intervals[middle].endMilliseconds <= start { lower = middle + 1 } else { upper = middle }
        }
        return intervals[lower...]
    }

    public func cueIndices(overlappingStart start: Int64, end: Int64) -> [Int] {
        let intervals = intervals(fromMilliseconds: start)
        var lower = intervals.startIndex
        guard lower < intervals.endIndex, intervals[lower].startMilliseconds < end else { return [] }
        let next = lower + 1
        if next == intervals.endIndex || intervals[next].startMilliseconds >= end {
            return intervals[lower].cueIndices
        }
        var indices = Set<Int>()
        while lower < intervals.endIndex, intervals[lower].startMilliseconds < end {
            indices.formUnion(intervals[lower].cueIndices)
            lower += 1
        }
        return indices.sorted()
    }
}
