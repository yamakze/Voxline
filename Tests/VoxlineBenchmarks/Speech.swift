import AVFoundation
import Accelerate
import Foundation
import Speech
import Synchronization
import Testing
import VoxlineCore
import VoxlineMedia
import VoxlineWhisperKit
import VoxlineTinyASR

private struct Sample: Decodable {
    let id: String
    let language: String
    let reference: String
}

private func usesCharacterScoring(_ language: String) -> Bool {
    let normalized = language.lowercased()
    return normalized == "zh" || normalized.hasPrefix("zh-") || normalized == "ja" || normalized == "yue"
}

private func tokens(_ text: String, language: String) -> [String] {
    let lower = text.lowercased()
    if usesCharacterScoring(language) { return lower.filter { $0.isLetter || $0.isNumber }.map(String.init) }
    return lower.split { !$0.isLetter && !$0.isNumber }.map(String.init)
}

private func edits(_ expected: [String], _ actual: [String]) -> Int {
    var previous = Array(0...actual.count)
    var current = Array(repeating: 0, count: actual.count + 1)
    for (i, token) in expected.enumerated() {
        current[0] = i + 1
        for (j, word) in actual.enumerated() {
            current[j + 1] = min(previous[j + 1] + 1, current[j] + 1, previous[j] + (token == word ? 0 : 1))
        }
        swap(&previous, &current)
    }
    return previous[actual.count]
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

private func readSamples(from url: URL, format: AVAudioFormat) throws -> [Float] {
    try autoreleasepool {
        let file = try AVAudioFile(forReading: url)
        try #require(file.processingFormat.sampleRate == format.sampleRate && file.processingFormat.channelCount == format.channelCount)
        let frames = try #require(AVAudioFrameCount(exactly: file.length))
        try #require(frames > 0)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }
}

private func diagnoseModelDirectory(_ directory: URL, model: String) -> String {
    if access(directory.path, R_OK) != 0 {
        let code = errno
        if code == EACCES || code == EPERM {
            return "无权读取模型目录 \(directory.path) (\(String(cString: strerror(code))))"
        }
        if code == ENOENT {
            return "模型目录不存在：\(directory.path)"
        }
        return "模型目录不可访问：\(directory.path) (\(String(cString: strerror(code))))"
    }
    let installed = (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?.sorted() ?? []
    let available = installed.isEmpty ? "目录为空" : "已发现：\(installed.joined(separator: ", "))"
    return "未安装指定 Whisper 模型 \(model)（\(available)）"
}

extension Benchmark {
    func speech() async throws {
        let engine = env["ENGINE"] ?? "whisper"
        let external = env["SPEECH_SAMPLES"].map { URL(filePath: $0) }
        let root = external ?? self.root.appending(path: "Quality/FLEURS")
        let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: root.appendingPathComponent("samples.json")))
        if external == nil { try #require(samples.map(\.language) == ["en", "en", "zh"]) }
        try #require(!samples.isEmpty && Set(samples.map(\.id)).count == samples.count)
        for sample in samples {
            try #require(!sample.id.isEmpty && !sample.id.contains("/"))
        }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        var fleursClips: [[Float]] = []
        if external == nil {
            for sample in samples {
                fleursClips.append(try readSamples(from: root.appendingPathComponent(sample.id + ".flac"), format: format))
            }
        }

        let scenarios: [(String, [Int])] = external != nil ? samples.indices.map { (samples[$0].id, [$0]) } : [("clean", [0]), ("technical", [2]), ("background", [1]), ("quiet-turn", [0, 1])]
        var whisperStore: WhisperModelStore?
        var whisperModel = ""
        var appleLocales: [String: String] = [:]

        var tinyStore: TinyASRModelStore?
        if engine == "tinyasr" {
            notes["model"] = TranscriptionSettings.tinyASRModelID
            notes["revision"] = TinyASRPack.revision
            tinyStore = TinyASRModelStore(directory: URL(filePath: try #require(env["VOXLINE_MODEL_DIRECTORY"])))
        } else if engine == "apple" {
            notes["model"] = TranscriptionSettings.appleSpeechModelID
            notes["revision"] = "system"
            let supported = await AppleSpeechProvider.supportedLanguages
            var missing = [String]()
            for language in Set(samples.map(\.language)).sorted() {
                let preferred = ["en": "en-US", "zh": "zh-CN", "ja": "ja-JP"][language]
                guard let locale = supported.first(where: { $0 == preferred }) ?? supported.first(where: { $0.hasPrefix(language + "-") }) else {
                    notes["skipped"] = "Apple 转写不支持 \(language)"
                    return
                }
                appleLocales[language] = locale
                let module = try await AppleSpeechProvider.transcriber(for: locale)
                let status = await AssetInventory.status(forModules: [module])
                if status != .installed { missing.append("\(locale): \(status)") }
            }
            if !missing.isEmpty {
                notes["skipped"] = "Apple 转写语言资源未安装：\(missing.joined(separator: ", "))"
                return
            }
        } else {
            whisperModel = env["MODEL"] ?? TranscriptionSettings.whisperKitBaseline.modelID
            let modelDir = URL(filePath: try #require(env["VOXLINE_MODEL_DIRECTORY"]))
            notes["model"] = whisperModel
            if access(modelDir.path, R_OK) != 0 {
                notes["revision"] = "unavailable"
                notes["skipped"] = diagnoseModelDirectory(modelDir, model: whisperModel)
                return
            }
            let store = WhisperModelStore(directory: modelDir)
            let inventory = try await store.inventory(modelID: whisperModel)
            notes["revision"] = inventory.revision
            switch inventory.state {
            case .missing:
                notes["skipped"] = diagnoseModelDirectory(modelDir, model: whisperModel)
                return
            case .incomplete(let reason): throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: reason])
            case .installed, .loaded: break
            }
            whisperStore = store
        }

        let start = ContinuousClock.now
        if let whisperStore {
            try await measure("model.load") { try await whisperStore.load(modelID: whisperModel) }
        }
        var seconds = 0.0
        var recognitionMs = 0.0
        var segmentationMs = 0.0
        var scoringMs = 0.0
        for (label, indices) in scenarios {
            let language = samples[indices[0]].language
            let reference = indices.map { samples[$0].reference }.joined(separator: " ")
            let url = directory.appendingPathComponent(label + ".wav")
            let duration: Int64 = try autoreleasepool {
                var pcm: [Float]
                if external != nil {
                    pcm = try readSamples(from: root.appendingPathComponent(samples[indices[0]].id + ".wav"), format: format)
                } else {
                    pcm = fleursClips[indices[0]]
                    if label == "quiet-turn" {
                        pcm += Array(repeating: 0, count: 8_000) + fleursClips[1].map { $0 * 0.006 }
                    } else if label == "background" {
                        // Original synthetic instrumental bed, identical on every run.
                        for i in pcm.indices {
                            let time = Double(i) / 16_000
                            let frequency = [146.83, 220, 164.81, 246.94, 185][Int(time * 2) % 5]
                            let phase = time.truncatingRemainder(dividingBy: 0.5)
                            pcm[i] += Float(0.04 * sin(2 * .pi * frequency * phase) * sin(2 * .pi * phase))
                        }
                    }
                }
                if env["LEVEL_SPEECH"] == "1" { levelSpeech(&pcm) }
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count)))
                buffer.frameLength = buffer.frameCapacity
                buffer.floatChannelData![0].update(from: pcm, count: pcm.count)
                try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
                return Int64((pcm.count + 15) / 16)
            }
            let audio = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 0, durationMilliseconds: duration)
            let firstToken = Mutex<ContinuousClock.Instant?>(nil)
            let began = ContinuousClock.now
            let evidence: TranscriptionEvidence
            if let tinyStore {
                let settings = TranscriptionSettings(provider: .tinyASR, modelID: TranscriptionSettings.tinyASRModelID,
                                                     languageMode: .specified, languageCode: language == "zh" ? "zh-Hans" : language)
                let provider = try TinyASRTranscriptionProvider(settings: settings, store: tinyStore) { progress in
                    if case .decoding = progress { firstToken.withLock { if $0 == nil { $0 = .now } } }
                }
                evidence = try await measure(label + ".recognition") { try await provider.transcribe(audio: audio, context: .empty) }
            } else if let whisperStore {
                let provider = try WhisperKitTranscriptionProvider(settings: .init(modelID: whisperModel, languageMode: .specified,
                    languageCode: language), store: whisperStore, evidenceDirectory: directory) { progress in
                    if case .decoding(let count) = progress, count > 0 {
                        firstToken.withLock { if $0 == nil { $0 = .now } }
                    }
                }
                evidence = try await measure(label + ".recognition") { try await provider.transcribe(audio: audio) }
            } else {
                let locale = try #require(appleLocales[language])
                let provider = try AppleSpeechProvider(settings: .init(provider: .appleSpeech,
                    modelID: TranscriptionSettings.appleSpeechModelID, languageMode: .specified, languageCode: locale)) { _ in }
                evidence = try await measure(label + ".recognition") { try await provider.transcribe(audio: audio, context: .empty) }
            }
            recognitionMs += try #require(values[label + ".recognition.ms"])
            let segStart = ContinuousClock.now
            let result = try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: duration)
            segmentationMs += segStart.duration(to: .now).milliseconds
            if label == "clean" { values["firstClip.segmented.ms"] = start.duration(to: .now).milliseconds }
            if let token = firstToken.withLock({ $0 }) {
                values[label + ".firstToken.ms"] = began.duration(to: token).milliseconds
            }
            let scoreStart = ContinuousClock.now
            let text = result.cues.map(\.sourceText).joined(separator: " ")
            let expected = tokens(reference, language: language)
            let distance = edits(expected, tokens(text, language: language))
            scoringMs += scoreStart.duration(to: .now).milliseconds
            let reasons = result.entries.flatMap(\.reviewReasons)
            seconds += Double(duration) / 1000
            try #require(!expected.isEmpty && !result.cues.isEmpty)
            values[label + (usesCharacterScoring(language) ? ".CER.pct" : ".WER.pct")] = 100 * Double(distance) / Double(expected.count)
            values[label + ".edits"] = Double(distance)
            values[label + ".tokens"] = Double(expected.count)
            values[label + ".cues"] = Double(result.cues.count)
            values[label + ".short"] = Double(reasons.count { $0 == .shortDisplay })
            values[label + ".long"] = Double(reasons.count { $0 == .exceedsDuration })
            values[label + ".missingTiming"] = Double(reasons.count { $0 == .missingWordTiming })
            notes["transcript.\(label)"] = text
        }
        let elapsed = start.duration(to: .now).milliseconds
        let modelLoadMs = values["model.load.ms"] ?? 0
        values["recognition.ms"] = recognitionMs
        values["segmentation.ms"] = segmentationMs
        values["scoring.ms"] = scoringMs
        values["pipeline.RTF"] = (modelLoadMs + recognitionMs + segmentationMs) / (1000 * seconds)
        values["total.ms"] = elapsed
        values["audio.seconds"] = seconds
        values["RTF"] = elapsed / (1000 * seconds)
    }
}


@Test func speechScoringCountsCharactersWordsAndEdits() {
    let chinese = tokens("桥下，15 米。", language: "zh")
    #expect(chinese == ["桥", "下", "1", "5", "米"])
    #expect(tokens("橋下，15 米。", language: "zh-Hant") == ["橋", "下", "1", "5", "米"])
    #expect(tokens("桥下，15 米。", language: "zh-Hans") == chinese)
    #expect(tokens("早晨，世界。", language: "yue") == ["早", "晨", "世", "界"])
    #expect(edits(chinese, tokens("桥上 5 米", language: "zh")) == 2)
    let english = tokens("A short, quiet turn.", language: "en")
    #expect(english == ["a", "short", "quiet", "turn"])
    #expect(edits(english, tokens("a quick turn", language: "en")) == 2)
    #expect(edits(english, []) == 4)
}
