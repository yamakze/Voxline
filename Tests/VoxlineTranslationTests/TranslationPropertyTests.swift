import Foundation
import Testing
@testable import VoxlineCore
@testable import VoxlineTranslation

private struct TranslationRNG {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state ^= state >> 12; state ^= state << 25; state ^= state >> 27
        return state &* 2_685_821_657_736_338_717
    }
    mutating func int(in range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1))
    }
}

@Suite("Translation request property invariants")
struct TranslationPropertyTests {
    @Test func reorderedInputsNeverCrashAndPayloadRespects12000ByteCeiling() throws {
        var rng = TranslationRNG(seed: 0x72A0_0001)

        for trial in 0..<150 {
            let cueCount = rng.int(in: 2...25)
            var cues: [SubtitleCue] = []
            for i in 0..<cueCount {
                // Deliberately include long context lines so naive context inclusion would exceed 12,000 bytes.
                let repeats = rng.int(in: 1...35)
                let text = String(repeating: "Sentence \(i) context block. ", count: repeats)
                cues.append(try SubtitleCue(
                    id: UUID(),
                    startMilliseconds: Int64(i * 1000),
                    endMilliseconds: Int64(i * 1000 + 800),
                    sourceText: text
                ))
            }

            // Pick a random non-empty subset of inputs in arbitrary (possibly reversed!) order.
            let subsetSize = rng.int(in: 1...min(5, cueCount))
            var chosenIndices = Array(0..<cueCount)
            for i in chosenIndices.indices {
                let j = rng.int(in: i...(chosenIndices.count - 1))
                chosenIndices.swapAt(i, j)
            }
            let inputs = chosenIndices.prefix(subsetSize).map { TranslationBatchInput(cues[$0]) }
            let request = try SubtitleTranslationRequest(inputs: inputs, cues: cues)

            // Check whether minimal payload (with no context) fits within 12,000 bytes.
            let minimalPayload = try JSONEncoder().encode(["subtitles": inputs.map { ["id": $0.cueID.uuidString, "text": $0.sourceText] }])
            if minimalPayload.count + 128 <= SubtitleTranslationBatchPlanner.maximumPayloadBytes {
                let payload = try request.payload(targetLanguage: "zh-Hans")
                #expect(payload.count <= SubtitleTranslationBatchPlanner.maximumPayloadBytes,
                        "Trial \(trial): payload \(payload.count) exceeded \(SubtitleTranslationBatchPlanner.maximumPayloadBytes)")
                let json = String(decoding: payload, as: UTF8.self)
                #expect(json.contains(inputs[0].cueID.uuidString))
            }
        }
    }
}
