import Foundation
import Testing
@testable import VoxlineCore

/// Deterministic xorshift64* PRNG for reproducible property-based tests.
private struct SeededRNG {
    private var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
    mutating func nextUInt64() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 2_685_821_657_736_338_717
    }
    mutating func int(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound) + 1
        return range.lowerBound + Int(nextUInt64() % span)
    }
    mutating func int64(in range: ClosedRange<Int64>) -> Int64 {
        let span = UInt64(range.upperBound - range.lowerBound) + 1
        return range.lowerBound + Int64(nextUInt64() % span)
    }
    mutating func bool() -> Bool { (nextUInt64() & 1) == 1 }
}

@Suite("Core property-based invariants")
struct CorePropertyTests {
    @Test func subtitleTimelineMatchesBruteForceOracleAcross200RandomTimelines() {
        var rng = SeededRNG(seed: 0xC0DE_0001)
        for trial in 0..<200 {
            let count = rng.int(in: 0...40)
            let forceNonOverlapping = (trial % 3 == 0)
            var ranges: [(start: Int64, end: Int64)] = []
            var cursor: Int64 = 0
            for _ in 0..<count {
                if forceNonOverlapping {
                    cursor += rng.int64(in: 0...200)
                    let dur = rng.int64(in: 0...400) // includes degenerate 0-length
                    ranges.append((cursor, cursor + dur))
                    cursor += dur
                } else {
                    let s = rng.int64(in: 0...1_500)
                    let d = rng.int64(in: -50...600) // includes inverted & 0-length
                    ranges.append((s, s + d))
                }
            }

            let timeline = SubtitleTimeline(ranges: ranges)

            // Structural invariants: strictly positive, sorted, non-overlapping, strictly ascending cueIndices.
            for idx in timeline.intervals.indices {
                let iv = timeline.intervals[idx]
                #expect(iv.endMilliseconds > iv.startMilliseconds)
                #expect(!iv.cueIndices.isEmpty)
                #expect(iv.cueIndices == iv.cueIndices.sorted())
                #expect(Set(iv.cueIndices).count == iv.cueIndices.count)
                if idx > 0 {
                    #expect(iv.startMilliseconds >= timeline.intervals[idx - 1].endMilliseconds)
                }
            }

            // Point-query equivalence against brute-force oracle at every boundary and midpoint.
            var probes: Set<Int64> = [-1, 0, 1, 2_000]
            for r in ranges {
                probes.insert(r.start - 1); probes.insert(r.start); probes.insert(r.start + 1)
                probes.insert(r.end - 1); probes.insert(r.end); probes.insert(r.end + 1)
                probes.insert((r.start + r.end) / 2)
            }
            for t in probes {
                let expected = ranges.enumerated().compactMap { i, r in
                    (r.end > r.start && r.start <= t && t < r.end) ? i : nil
                }
                let actual = timeline.interval(atMilliseconds: t)?.cueIndices ?? []
                #expect(actual == expected, "Trial \(trial) point \(t): expected \(expected), got \(actual)")
            }

            // Range-overlap equivalence against brute-force oracle.
            for _ in 0..<15 {
                let qStart = rng.int64(in: -50...1_600)
                let qEnd = qStart + rng.int64(in: 1...800)
                let expected = ranges.enumerated().compactMap { i, r in
                    (r.end > r.start && r.start < qEnd && r.end > qStart) ? i : nil
                }
                let actual = timeline.cueIndices(overlappingStart: qStart, end: qEnd)
                #expect(actual == expected, "Trial \(trial) range [\(qStart), \(qEnd)): expected \(expected), got \(actual)")
            }
        }
    }

    @Test func subtitleSegmenterPreservesCanonicalTextAndHandlesBoundaryCounterexamples() throws {
        var rng = SeededRNG(seed: 0xC0DE_0002)
        let vocab = ["Hello", "world.", "Swift", "iCloud", "你好", "世界，", "测试", "音轨！", "sync", "media?"]
        let dummyURL = URL(fileURLWithPath: "/tmp/dummy.wav")

        for trial in 0..<120 {
            let wordCount = rng.int(in: 1...30)
            var words: [RawWordTiming] = []
            var cursorMs: Int64 = rng.int64(in: 0...500)
            var lastEndMs: Int64 = cursorMs
            for idx in 0..<wordCount {
                let token = vocab[rng.int(in: 0...(vocab.count - 1))]
                let isTrailingZero = (idx > 0 && rng.int(in: 0...8) == 0)
                let start: Int64
                let dur: Int64
                if isTrailingZero {
                    // Trailing zero-duration word within 50 ms of the preceding positive word.
                    start = lastEndMs + rng.int64(in: 0...45)
                    dur = 0
                } else {
                    let overlap: Int64 = (idx > 0 && rng.int(in: 0...4) == 0) ? rng.int64(in: 0...50) : 0
                    start = max(0, cursorMs - overlap)
                    dur = rng.int64(in: 60...450)
                }
                let end = start + dur
                words.append(RawWordTiming(text: token, startSeconds: Double(start) / 1000, endSeconds: Double(end) / 1000, probability: 0.9))
                lastEndMs = max(lastEndMs, end)
                cursorMs = lastEndMs + (isTrailingZero ? 0 : rng.int64(in: 0...120))
            }

            let segStart = words.first!.startSeconds
            let segEnd = max(segStart + 0.01, words.map(\.endSeconds).max()!)
            let mediaDuration = max(100, Int64((segEnd * 1000).rounded(.up)))
            let segment = RawTranscriptionSegment(
                startSeconds: segStart,
                endSeconds: segEnd,
                text: words.map(\.text).joined(separator: " "),
                words: words
            )
            // Test exact +1 ms fractional tail boundary (audio.duration == mediaDuration + 1).
            let audio = try TranscriptionAudio(localURL: dummyURL, sourceStartMilliseconds: 0, durationMilliseconds: mediaDuration + 1)
            var evidence = TranscriptionEvidence(settings: .whisperKitBaseline, audio: audio)
            evidence.segments = [segment]
            evidence.outcome = .completed

            let result = try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: mediaDuration)
            #expect(!result.cues.isEmpty)

            // Invariant 1: lossless canonical text preservation.
            let expectedCanonical = segment.text.precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace }
            let actualCanonical = result.cues.map(\.sourceText).joined().precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace }
            #expect(actualCanonical == expectedCanonical, "Trial \(trial): text loss")

            // Invariant 2: strictly positive, non-overlapping cues within media bounds.
            for i in result.cues.indices {
                let cue = result.cues[i]
                #expect(cue.startMilliseconds >= 0)
                #expect(cue.endMilliseconds > cue.startMilliseconds)
                #expect(cue.endMilliseconds <= mediaDuration)
                if i > 0 {
                    #expect(cue.startMilliseconds >= result.cues[i - 1].endMilliseconds)
                }
            }
        }

        // Counterexample guard: standalone zero-duration word with no prior positive cue MUST still be rejected.
        let zeroOnly = RawWordTiming(text: "oops", startSeconds: 0.1, endSeconds: 0.1, probability: 0.5)
        let badAudio = try TranscriptionAudio(localURL: dummyURL, sourceStartMilliseconds: 0, durationMilliseconds: 1_000)
        var badEvidence = TranscriptionEvidence(settings: .whisperKitBaseline, audio: badAudio)
        badEvidence.segments = [RawTranscriptionSegment(startSeconds: 0.1, endSeconds: 0.2, text: "oops", words: [zeroOnly])]
        badEvidence.outcome = .completed
        #expect(throws: SubtitleSegmentationError.invalidCueTiming(0)) {
            _ = try SubtitleSegmenter.segment(badEvidence, sourceID: UUID(), mediaDurationMilliseconds: 1_000)
        }
    }

    @Test func srtExportImportRoundTripsLosslesslyAcross150RandomTimelines() throws {
        var rng = SeededRNG(seed: 0xC0DE_0003)
        let phrases = ["Hello world", "你好，世界！", "Line one\nLine two", "Testing 123...", "日本語テスト", "Café résumé"]

        for trial in 0..<150 {
            let count = rng.int(in: 1...30)
            var cues: [SubtitleCue] = []
            var t: Int64 = rng.int64(in: 0...10_000)
            if trial % 10 == 0 { t += 360_000_000 } // > 100 hours timestamp test
            for _ in 0..<count {
                let dur = rng.int64(in: 100...4_000)
                let text = phrases[rng.int(in: 0...(phrases.count - 1))]
                cues.append(try SubtitleCue(id: UUID(), startMilliseconds: t, endMilliseconds: t + dur, sourceText: text))
                t += rng.int64(in: 50...3_000) // includes overlaps and gaps
            }
            let srt = try SubtitleExporter.generateSRT(cues: cues, kind: .source)
            let parsed = try SubtitleImporter.parse(srt, format: .srt)
            #expect(parsed.count == cues.count, "Trial \(trial): cue count mismatch")
            for (orig, imp) in zip(cues, parsed) {
                #expect(imp.startMilliseconds == orig.startMilliseconds)
                #expect(imp.endMilliseconds == orig.endMilliseconds)
                #expect(imp.text == orig.sourceText)
            }
        }
    }

    @Test func subtitleEditingAndOffsetSequencesPreserveTimelineInvariants() throws {
        var rng = SeededRNG(seed: 0xC0DE_0004)
        let media = try MediaIdentity(
            fileName: "sample.mp4", byteCount: 4096,
            fingerprint: String(repeating: "a", count: 64),
            durationMilliseconds: 600_000, audioTrackID: 1
        )

        for _ in 0..<60 {
            var item = TaskMediaItem(title: "sample", kind: .video, source: .localFile(fileName: media.fileName), media: media)
            var t: Int64 = 1_000
            for i in 0..<12 {
                item.cues.append(try SubtitleCue(id: UUID(), startMilliseconds: t, endMilliseconds: t + 2_000, sourceText: "Cue \(i)"))
                t += 2_500
            }

            for step in 0..<25 {
                let op = rng.int(in: 0...5)
                let snapshot = item.cues
                switch op {
                case 0: // insert
                    let s = rng.int64(in: 0...500_000)
                    let newCue = try SubtitleCue(id: UUID(), startMilliseconds: s, endMilliseconds: s + 1_200, sourceText: "Ins \(step)")
                    try item.insertSubtitle(newCue)
                case 1 where !item.cues.isEmpty: // edit source text
                    let idx = rng.int(in: 0...(item.cues.count - 1))
                    let oldRev = item.cues[idx].sourceRevision
                    let target = item.cues[idx]
                    try item.editSubtitle(comparedTo: target, sourceText: "Edited \(step) \(idx)", translationText: "")
                    if let updated = item.cues.first(where: { $0.id == target.id }) {
                        #expect(updated.sourceRevision == oldRev + 1)
                    }
                case 2 where !item.cues.isEmpty: // split
                    let idx = rng.int(in: 0...(item.cues.count - 1))
                    let c = item.cues[idx]
                    if c.endMilliseconds - c.startMilliseconds >= 4 {
                        let mid = (c.startMilliseconds + c.endMilliseconds) / 2
                        try item.splitSubtitle(comparedTo: c, atMilliseconds: mid,
                            firstSourceText: "A \(step)", secondSourceText: "B \(step)",
                            firstTranslationText: "", secondTranslationText: "")
                    }
                case 3 where item.cues.count >= 2: // merge adjacent
                    let idx = rng.int(in: 0...(item.cues.count - 2))
                    let pair = [item.cues[idx], item.cues[idx + 1]]
                    try item.mergeSubtitles(comparedTo: pair, sourceText: "Merged \(step)", translationText: "")
                case 4 where item.cues.count > 1: // delete
                    let idx = rng.int(in: 0...(item.cues.count - 1))
                    try item.deleteSubtitles(comparedTo: [item.cues[idx]])
                case 5 where !item.cues.isEmpty: // shift within bounds
                    let minStart = item.cues.map(\.startMilliseconds).min()!
                    let maxEnd = item.cues.map(\.endMilliseconds).max()!
                    let lo = max(-5_000, -minStart)
                    let hi = min(5_000, media.durationMilliseconds - maxEnd)
                    if lo <= hi {
                        let delta = rng.int64(in: lo...hi)
                        let shifted = try SubtitleTimeOffset.shifted(item.cues, by: delta, withinDuration: media.durationMilliseconds)
                        try item.replaceSubtitles(shifted, comparedTo: snapshot)
                    }
                default: break
                }
                try SubtitleCue.validateTimeline(item.cues, within: media)
            }
        }
    }

    @Test func mediaIdentityToleranceAndTaskValidationInvariants() throws {
        var rng = SeededRNG(seed: 0xC0DE_0005)
        for _ in 0..<200 {
            let baseDuration = rng.int64(in: 100...10_000_000)
            let bytes = rng.int64(in: 1...10_000_000)
            let trackID = Int32(rng.int(in: 1...8))
            let hex = String(repeating: "f", count: 64)
            let a = try MediaIdentity(fileName: "a.mp4", byteCount: bytes, fingerprint: hex, durationMilliseconds: baseDuration, audioTrackID: trackID)
            #expect(a.matchesContent(of: a)) // reflexivity

            let delta = rng.int64(in: -5...5)
            let b = try MediaIdentity(fileName: "b.mp4", byteCount: bytes, fingerprint: hex, durationMilliseconds: max(1, baseDuration + delta), audioTrackID: trackID)
            let actualDiff = abs(a.durationMilliseconds - b.durationMilliseconds)
            #expect(a.matchesContent(of: b) == b.matchesContent(of: a)) // symmetry
            #expect(a.matchesContent(of: b) == (actualDiff <= 2))
        }

        // Invariant: .needsTranslation requires startedAt != nil AND item.media != nil.
        let media = try MediaIdentity(fileName: "clip.mp4", byteCount: 100, fingerprint: String(repeating: "a", count: 64), durationMilliseconds: 5_000, audioTrackID: 1)
        var unstartedItem = TaskMediaItem(title: "clip", kind: .video, source: .localFile(fileName: media.fileName), media: media)
        unstartedItem.status = .needsTranslation
        let unstartedTask = ProcessingTask(items: [unstartedItem])
        #expect(throws: TaskValidationError.workBeforeStart(unstartedItem.id)) { try unstartedTask.validate() }

        // Invariant: TranscriptionChunkRange permits +1 ms fractional tail and rejects +2 ms.
        try TranscriptionChunkRange(sourceStartMilliseconds: 0, durationMilliseconds: 5_001).validate(within: media)
        #expect(throws: CheckpointError.invalidRange) {
            try TranscriptionChunkRange(sourceStartMilliseconds: 0, durationMilliseconds: 5_002).validate(within: media)
        }

        // Invariant: associateMedia resets zero-progress checkpoint & failed status, preserves partial progress on foreign relink,
        // and allows same-content relink during partial transcription.
        let media2 = try MediaIdentity(fileName: "clip2.mp4", byteCount: 200, fingerprint: String(repeating: "b", count: 64), durationMilliseconds: 8_000, audioTrackID: 2)
        var zeroProgressItem = TaskMediaItem(title: "clip", kind: .video, source: .localFile(fileName: media.fileName), media: media)
        try zeroProgressItem.initializeCheckpoint(parameters: .baseline, ranges: [.init(sourceStartMilliseconds: 0, durationMilliseconds: 5_000)])
        zeroProgressItem.status = .failed(reason: "network error")
        try zeroProgressItem.associateMedia(media2)
        #expect(zeroProgressItem.checkpoint == nil)
        #expect(zeroProgressItem.status == .pending)
        #expect(zeroProgressItem.media == media2)
        #expect(zeroProgressItem.canResumeProcessing)

        // Partial transcription: chunk 0 completed with cue, chunk 1 still pending.
        var partialItem = TaskMediaItem(title: "partial", kind: .video, source: .localFile(fileName: media.fileName), media: media)
        try partialItem.initializeCheckpoint(parameters: .baseline, ranges: [
            .init(sourceStartMilliseconds: 0, durationMilliseconds: 2_500),
            .init(sourceStartMilliseconds: 2_500, durationMilliseconds: 2_500)
        ])
        let chunk0ID = try #require(partialItem.checkpoint?.chunks.first?.id)
        let sourceID = try partialItem.beginTranscriptionChunk(chunk0ID)
        let audio = try TranscriptionAudio(localURL: URL(fileURLWithPath: "/tmp/chunk0.wav"), sourceStartMilliseconds: 0, durationMilliseconds: 2_500)
        var ev = TranscriptionEvidence(settings: .whisperKitBaseline, audio: audio)
        ev.segments = [RawTranscriptionSegment(startSeconds: 0.1, endSeconds: 1.0, text: "hello", words: nil)]
        ev.outcome = .completed
        let seg = try SubtitleSegmenter.segment(ev, sourceID: sourceID, mediaDurationMilliseconds: 5_000)
        try partialItem.commitTranscriptionChunk(chunk0ID, result: seg)
        partialItem.status = .interrupted(stage: .transcription)
        let partialSnapshot = partialItem

        // Switching to a different file or audio track mid-transcription MUST throw and keep partial progress intact.
        #expect(throws: CheckpointError.existingResults) {
            try partialItem.associateMedia(media2)
        }
        #expect(partialItem == partialSnapshot)
        #expect(partialItem.canResumeProcessing)

        // Relinking the same content (e.g. moved path / ±1 ms duration) preserves checkpoint and remains resumable.
        let relocated = try MediaIdentity(fileName: "relocated.mp4", byteCount: media.byteCount, fingerprint: media.fingerprint,
                                          durationMilliseconds: media.durationMilliseconds + 1, audioTrackID: media.audioTrackID)
        try partialItem.associateMedia(relocated)
        #expect(partialItem.checkpoint != nil)
        #expect(partialItem.canResumeProcessing)
    }
}
