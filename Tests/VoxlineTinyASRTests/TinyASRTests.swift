import Foundation
import Testing
import VoxlineCore
@testable import VoxlineTinyASR

@Suite("TinyASR engine contracts")
struct TinyASRTests {
    @Test func storeValidatesPacksRejectsDirectoriesCleansOrphanVADGuardsConcurrencyAndLinksCFFI() async throws {
        let automatic = TranscriptionSettings(provider: .tinyASR, modelID: TranscriptionSettings.tinyASRModelID, languageMode: .automatic)
        #expect(throws: DomainValidationError.invalidSourceLanguage) { try automatic.validate() }
        let unsupported = TranscriptionSettings(provider: .tinyASR, modelID: TranscriptionSettings.tinyASRModelID,
                                                languageMode: .specified, languageCode: "unknown")
        #expect(throws: DomainValidationError.invalidSourceLanguage) {
            _ = try TinyASRTranscriptionProvider(settings: unsupported) { _ in }
        }
        #expect(TinyASRError.missingPack.blocksTranscription)
        #expect(TinyASRError.invalidPack.blocksTranscription)
        #expect(!TinyASRError.busy.blocksTranscription)

        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TinyASRModelStore(directory: root)
        let chinese = try #require(TinyASRPack.pack(for: "zh-Hans"))
        let english = try #require(TinyASRPack.pack(for: "en"))
        #expect(TinyASRPack.pack(for: "zh-Hant")?.id == chinese.id)
        await #expect(throws: TinyASRError.invalidPack) { try await store.install(chinese, archive: URL(filePath: #filePath)) }
        #expect(!(await store.installed(chinese)))

        // A directory matching a pack name must not count as an installed regular file.
        try FileManager.default.createDirectory(at: root.appending(path: chinese.id), withIntermediateDirectories: true)
        try Data("bad-vad".utf8).write(to: root.appending(path: TinyASRPack.vad.id))
        #expect(!(await store.installed(chinese)))
        #expect(try await store.inventory().installed.isEmpty)
        try FileManager.default.removeItem(at: root.appending(path: chinese.id))

        // Multi-pack removal retains shared VAD until the last pack is removed, and inventory cleans stale temp files.
        try Data("bad-zh".utf8).write(to: root.appending(path: chinese.id))
        try Data("bad-en".utf8).write(to: root.appending(path: english.id))
        let staleTemp = root.appending(path: "tinyasr-stale.tmp")
        try Data("stale".utf8).write(to: staleTemp)
        let before = try await store.inventory()
        #expect(before.installed == [chinese.id, english.id])
        #expect(before.bytes == Int64("bad-vad".utf8.count + "bad-zh".utf8.count + "bad-en".utf8.count))
        #expect(!FileManager.default.fileExists(atPath: staleTemp.path))

        // Manager refresh works even when invoked from a cancelled task context.
        let manager = await MainActor.run { TinyASRModelManager(store: store) }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await manager.refresh()
        }
        await cancelled.value
        let refreshedInstalled = await MainActor.run { manager.installed }
        #expect(refreshedInstalled == [chinese.id, english.id])

        // Exercise real C FFI symbol linkage while keeping internal Rust diagnostics out of user-facing error text.
        let stubAudio = try TranscriptionAudio(localURL: root.appending(path: "unused.wav"),
                                               sourceStartMilliseconds: 0, durationMilliseconds: 1000)
        let provider = try TinyASRTranscriptionProvider(
            settings: TranscriptionSettings(provider: .tinyASR, modelID: TranscriptionSettings.tinyASRModelID,
                                            languageMode: .specified, languageCode: "en"),
            store: store
        ) { _ in }
        do {
            _ = try await provider.transcribe(audio: stubAudio, context: .empty)
            Issue.record("Expected corrupt stub model to fail C FFI load")
        } catch let failure as TranscriptionFailure {
            #expect(failure.cause as? TinyASRError == .invalidPack)
            #expect(failure.evidence.failureReason == TinyASRError.invalidPack.localizedDescription)
        }

        // Removing a pack while recognition holds it must fail explicitly with .busy.
        let (entered, markEntered) = AsyncStream<Void>.makeStream()
        let (release, markRelease) = AsyncStream<Void>.makeStream()
        let recognitionTask = Task {
            try await store.withInstalledPack(english) { _, _ in
                markEntered.yield()
                markEntered.finish()
                for await _ in release {}
            }
        }
        for await _ in entered {}
        await #expect(throws: TinyASRError.busy) { try await store.remove(english) }
        markRelease.yield()
        markRelease.finish()
        try await recognitionTask.value

        try await store.remove(english)
        #expect(await store.installed(chinese))
        #expect(FileManager.default.fileExists(atPath: root.appending(path: TinyASRPack.vad.id).path))
        try await store.remove(chinese)
        #expect(try await store.inventory() == .init(installed: [], bytes: 0))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: TinyASRPack.vad.id).path))

        // Removing a lone pack when VAD is already absent must not fail.
        try Data("lone".utf8).write(to: root.appending(path: chinese.id))
        try await store.remove(chinese)
        #expect(try await store.inventory().bytes == 0)
    }

    @Test func normalizerCompressesOverrunningTailOnceAndHandlesSubMillisecondWindows() throws {
        typealias Word = TinyASRTranscriptionProvider.Word
        typealias Normalizer = TinyASRTranscriptionProvider.SegmentNormalizer

        // Identical raw timestamps must allocate identical durations regardless of FFI batch boundaries.
        let wordA = Word(text: "A", start: 0.80, end: 1.00)
        let wordB = Word(text: "B", start: 1.00, end: 1.20)
        let wordC = Word(text: "C", start: 1.20, end: 1.40)

        var singleBatchSegments: [RawTranscriptionSegment] = []
        var singleNormalizer = Normalizer(offset: 0, duration: 1.0)
        singleNormalizer.append([wordA, wordB, wordC], to: &singleBatchSegments)

        var splitBatchSegments: [RawTranscriptionSegment] = []
        var splitNormalizer = Normalizer(offset: 0, duration: 1.0)
        splitNormalizer.append([wordA, wordB], to: &splitBatchSegments)
        splitNormalizer.append([wordC], to: &splitBatchSegments)

        #expect(splitBatchSegments == singleBatchSegments)
        let splitWords = try #require(splitBatchSegments.first?.words)
        #expect(splitWords.count == 3)
        for word in splitWords {
            let durationMs = (word.endSeconds - word.startSeconds) * 1000
            #expect(abs(durationMs - (200.0 / 3.0)) < 0.01)
        }

        // CJK tail overrun joins without stray spaces or artificial gaps and passes SubtitleSegmenter.
        let settings = TranscriptionSettings(provider: .tinyASR, modelID: TranscriptionSettings.tinyASRModelID,
                                             languageMode: .specified, languageCode: "zh-Hans")
        let audio = try TranscriptionAudio(localURL: URL(filePath: "/tmp/chunk.wav"),
                                           sourceStartMilliseconds: 30_000, durationMilliseconds: 1_000)
        var evidence = TranscriptionEvidence(settings: settings, audio: audio)
        var normalizer = Normalizer(offset: 30, duration: 1)
        normalizer.append([
            Word(text: "你", start: 0.70, end: 0.86, join: false),
            Word(text: "好", start: 0.86, end: 1.02, join: true),
            Word(text: "世", start: 1.02, end: 1.14, join: true),
            Word(text: "界。", start: 1.14, end: 1.24, join: true),
        ], to: &evidence.segments)
        normalizer.append([
            Word(text: "尾", start: 1.24, end: 1.32, join: false),
            Word(text: "字", start: 1.32, end: 1.40, join: true),
        ], to: &evidence.segments)
        evidence.outcome = .completed
        let segmented = try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: 31_000)
        #expect(segmented.cues.map(\.sourceText).joined() == "你好世界。尾字")
        #expect(segmented.cues.allSatisfy { $0.startMilliseconds >= 30_000 && $0.endMilliseconds <= 31_000 })
        let words = try #require(evidence.segments.first?.words)
        let boundaryIndex = try #require(words.firstIndex(where: { $0.text == "尾" }))
        #expect(words[boundaryIndex].startSeconds - words[boundaryIndex - 1].endSeconds < 0.001)

        // Narrow tail window where compressed words drop below 1 ms falls back to segment timing safely.
        var narrowEvidence = TranscriptionEvidence(settings: settings, audio: audio)
        var narrowNormalizer = Normalizer(offset: 30, duration: 1)
        narrowNormalizer.append([Word(text: "好。", start: 0.995, end: 0.999, join: false)], to: &narrowEvidence.segments)
        narrowNormalizer.append([Word(text: "再", start: 0.9992, end: 1.04, join: false),
                                 Word(text: "见。", start: 1.04, end: 1.08, join: true)], to: &narrowEvidence.segments)
        narrowNormalizer.append([Word(text: "啊", start: 1.08, end: 1.12, join: false)], to: &narrowEvidence.segments)
        narrowEvidence.outcome = .completed
        let narrowSegmented = try SubtitleSegmenter.segment(narrowEvidence, sourceID: UUID(), mediaDurationMilliseconds: 31_000)
        #expect(narrowSegmented.cues.map(\.sourceText).joined() == "好。再见。啊")
        #expect(narrowSegmented.entries.last?.alignment == .segment)

        // Merged tail starting inside the final millisecond collapses the combined segment cleanly.
        var mergedNarrow = TranscriptionEvidence(settings: settings, audio: audio)
        var mergedNormalizer = Normalizer(offset: 30, duration: 1)
        mergedNormalizer.append([Word(text: "好。", start: 0.995, end: 0.999, join: false)], to: &mergedNarrow.segments)
        mergedNormalizer.append([Word(text: "再", start: 0.9996, end: 1.04, join: false),
                                 Word(text: "见。", start: 1.04, end: 1.08, join: true)], to: &mergedNarrow.segments)
        mergedNarrow.outcome = .completed
        let mergedSegmented = try SubtitleSegmenter.segment(mergedNarrow, sourceID: UUID(), mediaDurationMilliseconds: 31_000)
        #expect(mergedSegmented.cues.map(\.sourceText).joined() == "好。再见。")
        #expect(mergedSegmented.entries.count == 1 && mergedSegmented.entries[0].alignment == .segment)

        // 1 ms ultra-short chunk containing multiple punctuated sentences must not fail rounding validation.
        let microAudio = try TranscriptionAudio(localURL: URL(filePath: "/tmp/micro.wav"),
                                                sourceStartMilliseconds: 30_000, durationMilliseconds: 1)
        var microEvidence = TranscriptionEvidence(settings: settings, audio: microAudio)
        var microNormalizer = Normalizer(offset: 30, duration: 0.001)
        microNormalizer.append([Word(text: "对。", start: 0.0, end: 0.04, join: false),
                                Word(text: "好。", start: 0.04, end: 0.08, join: false)], to: &microEvidence.segments)
        microEvidence.outcome = .completed
        let microSegmented = try SubtitleSegmenter.segment(microEvidence, sourceID: UUID(), mediaDurationMilliseconds: 30_001)
        #expect(microSegmented.cues.count == 1)
        #expect(microSegmented.cues[0].sourceText == "对。好。")
        #expect(microSegmented.cues[0].startMilliseconds == 30_000 && microSegmented.cues[0].endMilliseconds == 30_001)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXLINE_TINYASR_FIXTURES"] != nil))
    func mismatchedPackBlocksRecognitionBeforeAudioRead() async throws {
        let fixtures = URL(filePath: try #require(ProcessInfo.processInfo.environment["VOXLINE_TINYASR_FIXTURES"]))
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = TinyASRModelStore(directory: root)
        let english = try #require(TinyASRPack.pack(for: "en"))
        let chinese = try #require(TinyASRPack.pack(for: "zh-Hans"))
        let models = fixtures.appending(path: "models")
        try FileManager.default.copyItem(at: models.appending(path: english.id), to: store.url(chinese))
        try FileManager.default.copyItem(at: models.appending(path: TinyASRPack.vad.id), to: store.url(.vad))
        let provider = try TinyASRTranscriptionProvider(settings: .init(provider: .tinyASR,
            modelID: TranscriptionSettings.tinyASRModelID, languageMode: .specified, languageCode: "zh-Hans"), store: store) { _ in }
        let audio = try TranscriptionAudio(localURL: root.appending(path: "absent.wav"), sourceStartMilliseconds: 0, durationMilliseconds: 1000)
        do {
            _ = try await provider.transcribe(audio: audio, context: .empty)
            Issue.record("Expected mismatched model language to fail")
        } catch let failure as TranscriptionFailure {
            #expect(failure.cause as? TinyASRError == .invalidPack)
            #expect(failure.evidence.failureReason == TinyASRError.invalidPack.localizedDescription)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXLINE_TINYASR_FIXTURES"] != nil))
    func cancelledRecognitionRetainsPartialEvidenceSegments() async throws {
        let fixtures = URL(filePath: try #require(ProcessInfo.processInfo.environment["VOXLINE_TINYASR_FIXTURES"]))
        let store = TinyASRModelStore(directory: fixtures.appending(path: "models"))
        let audio = try TranscriptionAudio(localURL: fixtures.appending(path: "input.wav"), sourceStartMilliseconds: 0, durationMilliseconds: 60_000)
        let settings = TranscriptionSettings(provider: .tinyASR, modelID: TranscriptionSettings.tinyASRModelID,
                                             languageMode: .specified, languageCode: "en")
        let task = Task {
            let provider = try TinyASRTranscriptionProvider(settings: settings, store: store) { progress in
                if case .decoding = progress {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            return try await provider.transcribe(audio: audio, context: .empty)
        }
        do {
            _ = try await task.value
            Issue.record("Expected cancellation after first decoded segment")
        } catch let failure as TranscriptionFailure {
            #expect(failure.isCancelled)
            #expect(!failure.evidence.segments.isEmpty)
        }
    }
}
