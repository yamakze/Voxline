import AVFoundation
import Accelerate
import Foundation
import Testing
import Synchronization
import VoxlineCore
import VoxlineWhisperKit

private struct Sample: Decodable {
    let id: String
    let language: String
    let reference: String
}

private func tokens(_ text: String, language: String) -> [String] {
    let lower = text.lowercased()
    if language == "zh" { return lower.filter { $0.isLetter || $0.isNumber }.map(String.init) }
    return lower.split { !$0.isLetter && !$0.isNumber }.map(String.init)
}

private func edits(_ expected: [String], _ actual: [String]) -> Int {
    var row = Array(0...actual.count)
    for (i, token) in expected.enumerated() {
        let previous = row
        row[0] = i + 1
        for (j, word) in actual.enumerated() {
            row[j + 1] = min(previous[j + 1] + 1, row[j] + 1, previous[j] + (token == word ? 0 : 1))
        }
    }
    return row[actual.count]
}

// Experimental upward compression. Interpolate gain between 0.5 s blocks,
// with one block of lookahead and release to avoid clipping speech onsets.
private func levelSpeech(_ pcm: inout [Float]) {
    let block = 8_000
    let peaks = stride(from: 0, to: pcm.count, by: block).map { start in
        vDSP.maximumMagnitude(pcm[start..<min(start + block, pcm.count)])
    }
    var gain: Float = 1
    for i in peaks.indices {
        let peak = peaks[max(0, i - 1)...min(i + 1, peaks.count - 1)].max()!
        let next: Float = peak < 0.001 ? 1 : min(32, max(1, 0.15 / peak))
        let start = i * block
        for j in start..<min(start + block, pcm.count) {
            pcm[j] *= gain + (next - gain) * Float(j - start) / Float(block)
        }
        gain = next
    }
}

extension Benchmark {
    func speech() async throws {
        let model = env["MODEL"] ?? TranscriptionSettings.whisperKitBaseline.modelID
        let store = WhisperModelStore(directory: URL(filePath: try #require(env["VOXLINE_MODEL_DIRECTORY"])))
        notes["model"] = model
        let root = self.root.appending(path: "Quality/FLEURS")
        let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: root.appendingPathComponent("samples.json")))
        try #require(samples.map(\.language) == ["en", "en", "zh"])
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        var clips: [[Float]] = []
        for sample in samples {
            let file = try AVAudioFile(forReading: root.appendingPathComponent(sample.id + ".flac"))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            clips.append(Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))))
        }
        let inventory = try await store.inventory(modelID: model)
        notes["revision"] = inventory.revision
        switch inventory.state {
        case .missing:
            notes["skipped"] = "未找到可读取的本地 Whisper 模型，请检查 MODEL 和 VOXLINE_MODEL_DIRECTORY"
            return
        case .incomplete(let reason): throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: reason])
        case .installed, .loaded: break
        }
        let start = ContinuousClock.now
        try await measure("model.load") { try await store.load(modelID: model) }
        var seconds = 0.0
        for (label, indices) in [("clean", [0]), ("technical", [2]), ("background", [1]), ("quiet-turn", [0, 1])] {
            let language = samples[indices[0]].language
            let reference = indices.map { samples[$0].reference }.joined(separator: " ")
            var pcm = clips[indices[0]]
            if label == "quiet-turn" {
                pcm += Array(repeating: 0, count: 8_000) + clips[1].map { $0 * 0.006 }
            } else if label == "background" {
                // Original synthetic instrumental bed, identical on every run.
                for i in pcm.indices {
                    let time = Double(i) / 16_000
                    let frequency = [146.83, 220, 164.81, 246.94, 185][Int(time * 2) % 5]
                    let phase = time.truncatingRemainder(dividingBy: 0.5)
                    pcm[i] += Float(0.04 * sin(2 * .pi * frequency * phase) * sin(2 * .pi * phase))
                }
            }
            if env["LEVEL_SPEECH"] == "1" { levelSpeech(&pcm) }
            let url = directory.appendingPathComponent(label + ".wav")
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count)))
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData![0].update(from: pcm, count: pcm.count)
            try autoreleasepool { try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer) }
            let duration = Int64((pcm.count + 15) / 16)
            let audio = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 0, durationMilliseconds: duration)
            let firstToken = Mutex<ContinuousClock.Instant?>(nil)
            let began = ContinuousClock.now
            let provider = try WhisperKitTranscriptionProvider(settings: .init(modelID: model, languageMode: .specified,
                languageCode: language), store: store, evidenceDirectory: directory) { progress in
                if case .decoding(let count) = progress, count > 0 {
                    firstToken.withLock { if $0 == nil { $0 = .now } }
                }
            }
            let evidence = try await measure(label + ".recognition") { try await provider.transcribe(audio: audio) }
            let result = try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: duration)
            if label == "clean" { values["firstClip.segmented.ms"] = start.duration(to: .now).milliseconds }
            if let token = firstToken.withLock({ $0 }) {
                values[label + ".firstToken.ms"] = began.duration(to: token).milliseconds
            }
            let text = result.cues.map(\.sourceText).joined(separator: " ")
            let expected = tokens(reference, language: language)
            let distance = edits(expected, tokens(text, language: language))
            let reasons = result.entries.flatMap(\.reviewReasons)
            seconds += Double(duration) / 1000
            try #require(!expected.isEmpty && !result.cues.isEmpty)
            values[label + (language == "zh" ? ".CER.pct" : ".WER.pct")] = 100 * Double(distance) / Double(expected.count)
            values[label + ".edits"] = Double(distance)
            values[label + ".tokens"] = Double(expected.count)
            values[label + ".cues"] = Double(result.cues.count)
            values[label + ".short"] = Double(reasons.count { $0 == .shortDisplay })
            values[label + ".long"] = Double(reasons.count { $0 == .exceedsDuration })
            values[label + ".missingTiming"] = Double(reasons.count { $0 == .missingWordTiming })
            notes[label] = text
        }
        let elapsed = start.duration(to: .now).milliseconds
        values["total.ms"] = elapsed
        values["audio.seconds"] = seconds
        values["RTF"] = elapsed / (1000 * seconds)
    }
}


@Test func speechScoringCountsCharactersWordsAndEdits() {
    let chinese = tokens("桥下，15 米。", language: "zh")
    #expect(chinese == ["桥", "下", "1", "5", "米"])
    #expect(edits(chinese, tokens("桥上 5 米", language: "zh")) == 2)
    let english = tokens("A short, quiet turn.", language: "en")
    #expect(english == ["a", "short", "quiet", "turn"])
    #expect(edits(english, tokens("a quick turn", language: "en")) == 2)
    #expect(edits(english, []) == 4)
}
