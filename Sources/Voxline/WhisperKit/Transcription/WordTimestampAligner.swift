// Adapted from Argmax SegmentSeeker (MIT, Copyright © 2024 Argmax, Inc.).
// License: Licenses/Argmax-LICENSE.txt. Keep the pinned SDK's alignment rules,
// but read logical matrix indices instead of copying packed rows into an IOSurface.
import CoreML
import Foundation
internal import WhisperKit

enum WordTimestampAligner {
    /// Nil means the tokenizer cannot partition the recognition losslessly; use segment timing instead.
    static func align(segments: [TranscriptionSegment], alignmentWeights: MLMultiArray,
                      maxColumns: Int? = nil,
                      tokenizer: WhisperTokenizer, seek: Int,
                      prependPunctuations: String, appendPunctuations: String,
                      lastSpeechTimestamp: Float) throws -> [TranscriptionSegment]? {
        let tokens = segments.flatMap(\.tokens)
        var logProbabilities = [Float]()
        for segment in segments {
            guard segment.tokens.count == segment.tokenLogProbs.count else {
                throw WhisperTranscriptionError.invalidAlignment(String(localized: "词元与置信度数量不符。", bundle: voxlineLocalizationBundle))
            }
            for (token, probabilities) in zip(segment.tokens, segment.tokenLogProbs) {
                guard let probability = probabilities[token], probability.isFinite else {
                    throw WhisperTranscriptionError.invalidAlignment(String(localized: "词元置信度缺失或无效。", bundle: voxlineLocalizationBundle))
                }
                logProbabilities.append(probability)
            }
        }
        let (words, wordTokens) = tokenizer.splitToWordTokens(tokenIds: tokens)
        // The SDK Unicode splitter can leave an undecodable byte suffix unreturned.
        // Its partial word list must never replace the complete segment text.
        guard !wordTokens.isEmpty, words.count == wordTokens.count,
              wordTokens.allSatisfy({ !$0.isEmpty }), wordTokens.lazy.joined().elementsEqual(tokens) else { return nil }
        let path = try dynamicTimeWarping(alignmentWeights, tokenCount: tokens.count, maxColumns: maxColumns)
        guard let lastStep = path.last else {
            throw WhisperTranscriptionError.invalidAlignment(String(localized: "词对齐路径为空。", bundle: voxlineLocalizationBundle))
        }
        var alignment = [WordTiming]()
        var starts: [Float] = [0]
        var ends = [Float]()
        var previousToken = path.first?.token ?? 0
        for step in path where step.token != previousToken {
            previousToken = step.token
            let time = Float(step.column) * Float(WhisperKit.secondsPerTimeToken)
            starts.append(time)
            ends.append(time)
        }
        ends.append(Float(lastStep.column) * Float(WhisperKit.secondsPerTimeToken))
        guard starts.count == tokens.count, ends.count == tokens.count else {
            throw WhisperTranscriptionError.invalidAlignment(String(localized: "词对齐未完整覆盖识别词元。", bundle: voxlineLocalizationBundle))
        }
        var offset = 0
        for (word, group) in zip(words, wordTokens) {
            let end = offset + group.count
            let probability = exp(logProbabilities[offset..<end].reduce(0, +) / Float(group.count))
            alignment.append(WordTiming(word: word, tokens: group, start: starts[offset],
                end: ends[end - 1], probability: probability))
            offset = end
        }
        let seeker = SegmentSeeker()
        let durations = seeker.calculateWordDurationConstraints(alignment: alignment)
        alignment = seeker.truncateLongWordsAtSentenceBoundaries(alignment, maxDuration: durations.max)
        alignment = mergedPunctuations(alignment, prepended: prependPunctuations, appended: appendPunctuations)
        return seeker.updateSegmentsWithWordTimings(segments: segments, mergedAlignment: alignment,
            seek: seek, lastSpeechTimestamp: lastSpeechTimestamp, constrainedMedianDuration: durations.median,
            maxDuration: durations.max, tokenizer: tokenizer)
    }

    /// Same path and tie rules as the pinned SDK. Reads raw strided storage directly without copying the matrix.
    static func dynamicTimeWarping(_ matrix: MLMultiArray, tokenCount: Int, maxColumns: Int? = nil) throws -> [(token: Int, column: Int)] {
        let shape = matrix.shape.map(\.intValue)
        let strides = matrix.strides.map(\.intValue)
        guard shape.count == 2, strides.count == 2, tokenCount > 0, tokenCount <= shape[0], shape[1] > 0 else {
            throw WhisperTranscriptionError.invalidAlignment(String(localized: "对齐矩阵未覆盖识别词元。", bundle: voxlineLocalizationBundle))
        }
        let columns = maxColumns.map { min(shape[1], $0) } ?? shape[1]
        guard columns > 0 else {
            throw WhisperTranscriptionError.invalidAlignment(String(localized: "对齐矩阵未覆盖识别词元。", bundle: voxlineLocalizationBundle))
        }
        let rowStride = strides[0]
        let colStride = strides[1]
        let basePtr = matrix.dataPointer
        let dataType = matrix.dataType

        var previous = [Double](repeating: .infinity, count: columns + 1)
        var current = [Double](repeating: .infinity, count: columns + 1)
        previous[0] = 0
        let traceWidth = columns + 1
        var trace = [UInt8](repeating: 2, count: (tokenCount + 1) * traceWidth)

        @inline(__always)
        func runLoop(readWeight: (Int) -> Double) throws {
            for row in 1...tokenCount {
                let rowOffset = (row - 1) * rowStride
                let traceRow = row * traceWidth
                trace[traceRow] = 1
                current[0] = .infinity
                for column in 1...columns {
                    let weight = readWeight(rowOffset + (column - 1) * colStride)
                    guard weight.isFinite else {
                        throw WhisperTranscriptionError.invalidAlignment(String(localized: "词对齐权重无效。", bundle: voxlineLocalizationBundle))
                    }
                    let diagonal = previous[column - 1]
                    let up = previous[column]
                    let left = current[column - 1]
                    let cost: Double
                    let direction: UInt8
                    if diagonal < up && diagonal < left { cost = diagonal; direction = 0 }
                    else if up < diagonal && up < left { cost = up; direction = 1 }
                    else { cost = left; direction = 2 }
                    current[column] = cost - weight
                    trace[traceRow + column] = direction
                }
                swap(&previous, &current)
            }
        }

        switch dataType {
        case .double:
            let typed = basePtr.assumingMemoryBound(to: Double.self)
            try runLoop { typed[$0] }
        case .float32:
            let typed = basePtr.assumingMemoryBound(to: Float.self)
            try runLoop { Double(typed[$0]) }
        case .float16:
            let typed = basePtr.assumingMemoryBound(to: UInt16.self)
            try runLoop { Self.float16BitsToDouble(typed[$0]) }
        default:
            let weights = MLMultiArray(concatenating: [matrix], axis: 0, dataType: .double)
            let fallbackStrides = weights.strides.map(\.intValue)
            let typed = weights.dataPointer.assumingMemoryBound(to: Double.self)
            for row in 1...tokenCount {
                let traceRow = row * traceWidth
                trace[traceRow] = 1
                current[0] = .infinity
                for column in 1...columns {
                    let weight = typed[(row - 1) * fallbackStrides[0] + (column - 1) * fallbackStrides[1]]
                    guard weight.isFinite else {
                        throw WhisperTranscriptionError.invalidAlignment(String(localized: "词对齐权重无效。", bundle: voxlineLocalizationBundle))
                    }
                    let diagonal = previous[column - 1]
                    let up = previous[column]
                    let left = current[column - 1]
                    let cost: Double
                    let direction: UInt8
                    if diagonal < up && diagonal < left { cost = diagonal; direction = 0 }
                    else if up < diagonal && up < left { cost = up; direction = 1 }
                    else { cost = left; direction = 2 }
                    current[column] = cost - weight
                    trace[traceRow + column] = direction
                }
                swap(&previous, &current)
            }
        }

        var row = tokenCount
        var column = columns
        var path = [(token: Int, column: Int)]()
        path.reserveCapacity(tokenCount + columns)
        while row > 0 || column > 0 {
            path.append((row - 1, column - 1))
            switch trace[row * traceWidth + column] {
            case 0: row -= 1; column -= 1
            case 1: row -= 1
            default: column -= 1
            }
        }
        path.reverse()
        return path
    }

    @inline(__always)
    private static func float16BitsToDouble(_ bits: UInt16) -> Double {
        let sign: Double = (bits & 0x8000) != 0 ? -1.0 : 1.0
        let exponent = Int((bits >> 10) & 0x1F)
        let mantissa = Int(bits & 0x03FF)
        if exponent == 0 {
            return mantissa == 0 ? (sign < 0 ? -0.0 : 0.0) : sign * scalbn(Double(mantissa), -24)
        }
        if exponent == 31 {
            return mantissa == 0 ? sign * .infinity : .nan
        }
        return sign * scalbn(Double(mantissa | 0x0400), exponent - 25)
    }

    private static func mergedPunctuations(_ alignment: [WordTiming], prepended: String,
                                           appended: String) -> [WordTiming] {
        var prefixed = [WordTiming]()
        for var word in alignment {
            if let previous = prefixed.last,
               previous.word.unicodeScalars.first.map(CharacterSet.whitespaces.contains) == true,
               prepended.contains(previous.word.trimmingCharacters(in: .whitespaces)) {
                word.word = previous.word + word.word
                word.tokens = previous.tokens + word.tokens
                prefixed.removeLast()
            }
            prefixed.append(word)
        }
        var result = [WordTiming]()
        for word in prefixed {
            if let previous = result.last, !previous.word.hasSuffix(" "), appended.contains(word.word) {
                result[result.count - 1].word += word.word
                result[result.count - 1].tokens += word.tokens
            } else { result.append(word) }
        }
        return result.filter { !$0.word.isEmpty && !appended.contains($0.word) && !prepended.contains($0.word) }
    }
}
