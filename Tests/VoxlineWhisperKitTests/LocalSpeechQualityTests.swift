import AVFoundation
import Accelerate
import Foundation
import Testing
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

@Test(.enabled(if: ProcessInfo.processInfo.environment["VOXLINE_QUALITY"] == "1"))
func localSpeechQuality() async throws {
    let env = ProcessInfo.processInfo.environment
    let store = WhisperModelStore(directory: URL(fileURLWithPath: try #require(env["VOXLINE_MODEL_DIRECTORY"])))
    let model = env["VOXLINE_QUALITY_MODEL"].flatMap { $0.isEmpty ? nil : $0 } ?? TranscriptionSettings.whisperKitBaseline.modelID
    let root = URL(fileURLWithPath: "Quality/FLEURS", isDirectory: true)
    let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: root.appendingPathComponent("samples.json")))
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    var clips: [[Float]] = []
    for sample in samples {
        let file = try AVAudioFile(forReading: root.appendingPathComponent(sample.id + ".flac"))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        clips.append(Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))))
    }
    let start = ContinuousClock.now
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
        if env["VOXLINE_LEVEL_SPEECH"] == "1" { levelSpeech(&pcm) }
        let url = temp.appendingPathComponent(label + ".wav")
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count)))
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].update(from: pcm, count: pcm.count)
        try autoreleasepool { try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer) }
        let duration = Int64((pcm.count + 15) / 16)
        let audio = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 0, durationMilliseconds: duration)
        let provider = try WhisperKitTranscriptionProvider(settings: .init(modelID: model, languageMode: .specified,
            languageCode: language), store: store, evidenceDirectory: temp)
        let evidence = try await provider.transcribe(audio: audio)
        let result = try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: duration)
        let text = result.cues.map(\.sourceText).joined(separator: " ")
        let expected = tokens(reference, language: language)
        let distance = edits(expected, tokens(text, language: language))
        let reasons = result.entries.flatMap(\.reviewReasons)
        seconds += Double(duration) / 1000
        print("QUALITY \(label) \(language == "zh" ? "CER" : "WER")=\(distance)/\(expected.count) cues=\(result.cues.count) short=\(reasons.count { $0 == .shortDisplay }) long=\(reasons.count { $0 == .exceedsDuration }) missingTiming=\(reasons.count { $0 == .missingWordTiming }) \(text)")
        #expect(!result.cues.isEmpty)
    }
    let elapsed = start.duration(to: .now).components
    let wall = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    print("QUALITY leveling=\(env["VOXLINE_LEVEL_SPEECH"] == "1") model=\(model) audioSeconds=\(seconds) elapsed=\(wall) RTF=\(wall / seconds)")
}
