import AVFoundation
import Foundation
import Speech
import VoxlineCore

public enum AppleSpeechError: LocalizedError, TranscriptionBlockingError {
    case unavailable, missingAssets
    public var blocksTranscription: Bool { true }

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            String(localized: "此设备或所选语言不支持 Apple 转写。", bundle: voxlineLocalizationBundle)
        case .missingAssets:
            String(localized: "请在任务设置中下载 Apple 转写语言资源。", bundle: voxlineLocalizationBundle)
        }
    }
}

extension TranscriptionEvidence {
    mutating func appendSpeechResult(text: String, start: Double, end: Double, words: [RawWordTiming]) {
        let offset = Double(sourceStartMilliseconds) / 1000
        // Some locales omit attributes on punctuation. Preserve the whole result using its
        // segment range when word alignment would lose text or invent confidence values.
        let aligned = !words.isEmpty && words.map(\.text).joined().filter { !$0.isWhitespace } == text.filter { !$0.isWhitespace }
        segments.append(RawTranscriptionSegment(startSeconds: offset + start, endSeconds: offset + end,
            text: text, words: aligned ? words.map {
                RawWordTiming(text: $0.text, startSeconds: offset + $0.startSeconds,
                              endSeconds: offset + $0.endSeconds, probability: $0.probability)
            } : nil))
    }
}

@available(iOS 26, *)
public struct AppleSpeechProvider: TranscriptionProvider {
    private let settings: TranscriptionSettings
    private let progress: @Sendable (TranscriptionProgress) -> Void

    public init(settings: TranscriptionSettings, progress: @escaping @Sendable (TranscriptionProgress) -> Void) throws {
        try settings.validate()
        guard settings.provider == .appleSpeech else { throw AppleSpeechError.unavailable }
        self.settings = settings
        self.progress = progress
    }

    public static var supportedLanguages: [String] {
        get async {
            guard SpeechTranscriber.isAvailable else { return [] }
            return await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }
        }
    }

    public static func transcriber(for language: String) async throws -> SpeechTranscriber {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocales.first(where: { $0.identifier(.bcp47) == language })
        else { throw AppleSpeechError.unavailable }
        return SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                 attributeOptions: [.audioTimeRange, .transcriptionConfidence])
    }

    public func transcribe(audio: TranscriptionAudio, context: TranscriptionRunContext) async throws -> TranscriptionEvidence {
        var evidence = TranscriptionEvidence(settings: settings, audio: audio)
        do {
            try Task.checkCancellation()
            progress(.loadingModel)
            guard let language = settings.languageCode else { throw DomainValidationError.invalidSourceLanguage }
            let module = try await Self.transcriber(for: language)
            guard await AssetInventory.status(forModules: [module]) == .installed else { throw AppleSpeechError.missingAssets }
            progress(.readingAudio)
            let file = try AVAudioFile(forReading: audio.localURL)
            let analyzer = SpeechAnalyzer(modules: [module])
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
                for try await result in module.results where result.isFinal {
                    try Task.checkCancellation()
                    let words = result.text.runs.compactMap { run -> RawWordTiming? in
                        guard let range = run.audioTimeRange, let confidence = run.transcriptionConfidence else { return nil }
                        return RawWordTiming(text: String(result.text[run.range].characters),
                            startSeconds: range.start.seconds, endSeconds: range.end.seconds, probability: confidence)
                    }
                    evidence.appendSpeechResult(text: String(result.text.characters), start: result.range.start.seconds,
                                                end: result.range.end.seconds, words: words)
                }
            } onCancel: {
                Task { await analyzer.cancelAndFinishNow() }
            }
            try Task.checkCancellation()
            evidence.outcome = .completed
            progress(.completed(segmentCount: evidence.segments.count))
            return evidence
        } catch {
            evidence.outcome = Task.isCancelled || error is CancellationError ? .cancelled : .failed
            evidence.failureReason = error.localizedDescription
            throw TranscriptionFailure(cause: error, evidence: evidence, evidenceURL: nil)
        }
    }
}
