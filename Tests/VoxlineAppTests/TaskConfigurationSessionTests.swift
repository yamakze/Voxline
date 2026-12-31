import AVFoundation
import Foundation
import Testing
import VoxlineCore
import VoxlineMedia
import VoxlineTinyASR
@testable import VoxlineTranslation
import VoxlineWorkflow
@testable import VoxlineApp

@Suite("Task preparation commits", .serialized, .timeLimit(.minutes(1))) @MainActor
struct TaskConfigurationSessionTests {
    @Test func proofreadingAppearanceMergesIndependentFieldsWithoutChangingLocalFontSize() async throws {
        let a = UUID().uuidString, b = UUID().uuidString
        let one = try #require(UserDefaults(suiteName: a))
        let two = try #require(UserDefaults(suiteName: b))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(a)
        defer {
            one.removePersistentDomain(forName: a)
            two.removePersistentDomain(forName: b)
            try? FileManager.default.removeItem(at: root)
        }
        let left = AppearanceManager(defaults: one), right = AppearanceManager(defaults: two)
        let first = PreferenceSync(defaults: one, domain: .proofreading(left))
        let second = PreferenceSync(defaults: two, domain: .proofreading(right))
        let id = UUID()
        left.subtitleFont = .serif
        right.sourceFontSize = 26
        for store in [first, second] {
            store.connect(folder: root, repository: id)
            store.setEnabled(true)
            await store.waitUntilIdle()
            #expect(store.errorMessage == nil)
        }
        #expect(right.subtitleFont == .serif)
        #expect(right.sourceFontSize == 26)
        left.translationTone = .neutral
        right.playerStyle = .gradient
        first.localChange()
        await first.waitUntilIdle()
        second.localChange()
        await second.waitUntilIdle()
        first.connect(folder: root, repository: id)
        await first.waitUntilIdle()
        #expect(left.playerStyle == .gradient && right.translationTone == .neutral)
    }

    @Test func glossaryOptInMergesIndependentDeviceEditsAndRemovals() async throws {
        let a = UUID().uuidString, b = UUID().uuidString
        let one = try #require(UserDefaults(suiteName: a))
        let two = try #require(UserDefaults(suiteName: b))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(a)
        defer {
            one.removePersistentDomain(forName: a)
            two.removePersistentDomain(forName: b)
            try? FileManager.default.removeItem(at: root)
        }
        let first = CommonGlossaryStore(defaults: one)
        let second = CommonGlossaryStore(defaults: two)
        let id = UUID()
        first.sync.connect(folder: root, repository: id)
        second.sync.connect(folder: root, repository: id)
        let x = TranslationGlossaryEntry(source: "Sky", target: "天")
        let y = TranslationGlossaryEntry(source: "Cloud", target: "云")
        try first.save([x], for: "zh")
        #expect(!FileManager.default.fileExists(atPath: root.path))
        first.sync.setEnabled(true)
        await first.sync.waitUntilIdle()
        try second.save([y], for: "zh")
        second.sync.setEnabled(true)
        await second.sync.waitUntilIdle()
        #expect(second.sync.errorMessage == nil)
        #expect(try Set(second.terms(for: "zh")) == [x, y])
        try second.save([y], for: "zh")
        await second.sync.waitUntilIdle()
        first.sync.connect(folder: root, repository: id)
        await first.sync.waitUntilIdle()
        #expect(try first.terms(for: "zh") == [y])
        first.sync.connect(folder: root, repository: UUID())
        #expect(!first.sync.enabled)
        #expect(try first.terms(for: "zh") == [y])
    }

    @Test func rapidConsecutivePreferenceEditsDoNotRollBack() async throws {
        final class OneShotWriteBarrier: NSObject, NSFilePresenter, Sendable {
            let presentedItemURL: URL?
            let presentedItemOperationQueue = OperationQueue()
            let entered = DispatchSemaphore(value: 0)
            let proceed = DispatchSemaphore(value: 0)
            init(_ url: URL) { presentedItemURL = url }
            func relinquishPresentedItem(toWriter writer: @escaping @Sendable ((@Sendable () -> Void)?) -> Void) {
                entered.signal()
                if proceed.wait(timeout: .now() + 15) == .timedOut { Issue.record("Timed out waiting for preference write") }
                writer(nil)
            }
            func waitForWriter() async throws {
                let arrived = await withCheckedContinuation { continuation in
                    DispatchQueue.global().async { continuation.resume(returning: self.entered.wait(timeout: .now() + 5) == .success) }
                }
                try #require(arrived)
            }
        }
        let suiteA = UUID().uuidString, suiteB = UUID().uuidString
        let defaultsA = try #require(UserDefaults(suiteName: suiteA))
        let defaultsB = try #require(UserDefaults(suiteName: suiteB))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suiteA)
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
            try? FileManager.default.removeItem(at: root)
        }
        let repo = UUID()

        // 1) Proofreading A -> B -> A while B is writing must keep A and still adopt unrelated remote edits.
        let left = AppearanceManager(defaults: defaultsA), right = AppearanceManager(defaults: defaultsB)
        let styleSyncA = PreferenceSync(defaults: defaultsA, domain: .proofreading(left))
        let styleSyncB = PreferenceSync(defaults: defaultsB, domain: .proofreading(right))
        for sync in [styleSyncA, styleSyncB] {
            sync.connect(folder: root, repository: repo)
            sync.setEnabled(true)
            await sync.waitUntilIdle()
        }
        let deviceA = try #require(defaultsA.string(forKey: "voxline.sync.writer"))
        let styleFileA = root.appendingPathComponent("Proofreading/\(deviceA).json")
        right.playerStyle = .gradient
        styleSyncB.localChange()
        await styleSyncB.waitUntilIdle()

        let styleBarrier = OneShotWriteBarrier(styleFileA)
        NSFileCoordinator.addFilePresenter(styleBarrier)
        var styleReleased = false
        defer {
            if !styleReleased {
                NSFileCoordinator.removeFilePresenter(styleBarrier)
                styleBarrier.proceed.signal()
            }
        }
        left.subtitleFont = .serif
        styleSyncA.localChange()
        try await styleBarrier.waitForWriter()
        left.subtitleFont = .standard
        styleSyncA.localChange()
        NSFileCoordinator.removeFilePresenter(styleBarrier)
        styleReleased = true
        styleBarrier.proceed.signal()
        await styleSyncA.waitUntilIdle()
        #expect(left.subtitleFont == .standard)
        #expect(left.playerStyle == .gradient)

        // 2) Adding a glossary term then immediately deleting it while the add is writing keeps it deleted.
        let glossary = CommonGlossaryStore(defaults: defaultsA)
        glossary.sync.connect(folder: root, repository: repo)
        glossary.sync.setEnabled(true)
        await glossary.sync.waitUntilIdle()
        let glossaryFileA = root.appendingPathComponent("Glossaries/\(deviceA).json")
        let glossaryBarrier = OneShotWriteBarrier(glossaryFileA)
        NSFileCoordinator.addFilePresenter(glossaryBarrier)
        var glossaryReleased = false
        defer {
            if !glossaryReleased {
                NSFileCoordinator.removeFilePresenter(glossaryBarrier)
                glossaryBarrier.proceed.signal()
            }
        }
        try glossary.save([TranslationGlossaryEntry(source: "Sky", target: "天")], for: "zh")
        try await glossaryBarrier.waitForWriter()
        try glossary.save([], for: "zh")
        NSFileCoordinator.removeFilePresenter(glossaryBarrier)
        glossaryReleased = true
        glossaryBarrier.proceed.signal()
        await glossary.sync.waitUntilIdle()
        #expect(try glossary.terms(for: "zh").isEmpty)
    }

    @Test func commonGlossaryKeepsLanguageEditsIsolated() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let terms = [TranslationGlossaryEntry(source: "Cloud", target: "云")]
        let task = ProcessingTask(items: [])
        let session = TaskConfigurationSession(task: task, glossaryStore: .init(defaults: defaults))
        session.targetLanguage = "zh"
        try session.saveCommonGlossary(terms)
        #expect(try session.commonGlossary() == terms)
        session.targetLanguage = "ja"
        #expect(try session.commonGlossary().isEmpty)
        let japanese = [TranslationGlossaryEntry(source: "Cloud", target: "クラウド")]
        try session.saveCommonGlossary(japanese)
        #expect(throws: DomainValidationError.self) { try session.saveCommonGlossary(japanese + japanese) }
        let reopened = CommonGlossaryStore(defaults: defaults)
        #expect(try reopened.terms(for: "ja") == japanese)
        #expect(try reopened.terms(for: "zh") == terms)
    }

    @Test func appleSpeechRequiresExplicitInstalledLanguageAndPreservesOtherEngineDefaults() async throws {
        let task = ProcessingTask(items: [.init(title: "Audio", kind: .audio, source: .unassociated)])
        let session = TaskConfigurationSession(task: task)
        #expect(session.transcriptionProvider == .whisperKit)
        session.transcriptionProvider = .appleSpeech
        #expect(session.speechLanguage.isEmpty)
        session.speechLanguage = "zh-CN"
        #expect(session.preflightBlockReason == AppleSpeechError.unavailable.localizedDescription)
        session.speechLanguages = ["zh-CN"]
        #expect(session.preflightBlockReason == AppleSpeechError.missingAssets.localizedDescription)
        await #expect(throws: AppleSpeechError.self) {
            try await session.commit(comparedTo: { task }) { _ in Issue.record("Missing assets") }
        }
        session.speechAssetsReady = true
        let saved = try await session.commit(comparedTo: { task }) { _ in }
        let reopened = TaskConfigurationSession(task: saved)
        #expect(reopened.transcriptionProvider == .appleSpeech)
        #expect(reopened.speechLanguage == "zh-CN")
        #expect(!reopened.speechAssetsReady)
        session.speechLanguage = "ja-JP"
        #expect(!session.speechAssetsReady)
        reopened.transcriptionProvider = .whisperKit
        let switched = try await reopened.commit(comparedTo: { saved }) { _ in }
        #expect(switched.parameters.transcription == .whisperKitBaseline)
    }

    @Test func tinyASRRequiresExplicitInstalledLanguageAndPreservesOtherEngineDefaults() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TinyASRModelStore(directory: root)
        let manager = TinyASRModelManager(store: store)
        await manager.refresh()

        let task = ProcessingTask(items: [.init(title: "Audio", kind: .audio, source: .unassociated)])
        let session = TaskConfigurationSession(task: task, tinyASR: manager)
        session.transcriptionProvider = .tinyASR
        #expect(session.tinyLanguage.isEmpty)
        #expect(session.preflightBlockReason == L("请选择原文语言"))
        session.tinyLanguage = "zh-Hans"
        #expect(session.preflightBlockReason == TinyASRError.missingPack.localizedDescription)
        await #expect(throws: TinyASRError.missingPack) {
            try await session.commit(comparedTo: { task }) { _ in Issue.record("Missing TinyASR pack") }
        }

        let pack = try #require(TinyASRPack.pack(for: "zh-Hans"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("vad".utf8).write(to: root.appendingPathComponent("silero_vad.onnx"))
        try Data("zh".utf8).write(to: root.appendingPathComponent(pack.id))
        await manager.refresh()
        #expect(session.preflightBlockReason == nil)
        let saved = try await session.commit(comparedTo: { task }) { _ in }
        #expect(saved.parameters.transcription == TranscriptionSettings(
            provider: .tinyASR, modelID: TranscriptionSettings.tinyASRModelID,
            languageMode: .specified, languageCode: "zh-Hans"
        ))

        // Synced tasks whose transcription already settled remain editable on a device without the pack.
        let emptyManager = TinyASRModelManager(store: TinyASRModelStore(directory: root.appendingPathComponent("empty")))
        await emptyManager.refresh()
        let identity = try MediaIdentity(fileName: "done.wav", byteCount: 32044,
                                         fingerprint: String(repeating: "a", count: 64),
                                         durationMilliseconds: 1000, audioTrackID: 1)
        var settledTask = ProcessingTask(title: "Synced",
                                         items: [TaskMediaItem(title: "Done", kind: .audio, source: .associated(identity))],
                                         parameters: saved.parameters)
        try settledTask.recordStart()
        let chunkRange = TranscriptionChunkRange(sourceStartMilliseconds: 0, durationMilliseconds: 1000)
        let chunks = try settledTask.items[0].planExtractedAudio(parameters: saved.parameters, ranges: [chunkRange], through: 1000)
        let chunk = try #require(chunks.first)
        let sourceID = try settledTask.items[0].beginTranscriptionChunk(chunk.id)
        let audio = try TranscriptionAudio(localURL: root.appendingPathComponent("done.wav"),
                                           sourceStartMilliseconds: 0, durationMilliseconds: 1000)
        var evidence = TranscriptionEvidence(settings: saved.parameters.transcription, audio: audio)
        evidence.segments = [RawTranscriptionSegment(startSeconds: 0, endSeconds: 0.8, text: "你好",
                                                     words: [RawWordTiming(text: "你好", startSeconds: 0, endSeconds: 0.8, probability: nil)])]
        evidence.outcome = .completed
        let segmented = try SubtitleSegmenter.segment(evidence, sourceID: sourceID, mediaDurationMilliseconds: 1000)
        try settledTask.items[0].commitTranscriptionChunk(chunk.id, result: segmented)
        try settledTask.items[0].finishExtraction(ranges: [])
        let immutableSettledTask = settledTask
        let syncedSession = TaskConfigurationSession(task: immutableSettledTask, tinyASR: emptyManager)
        #expect(syncedSession.transcriptionProvider == .tinyASR)
        #expect(syncedSession.tinyLanguage == "zh-Hans")
        #expect(syncedSession.transcriptionPrompt.isEmpty)
        #expect(syncedSession.preflightBlockReason == nil)
        syncedSession.draftTitle = "Renamed"
        let renamed = try await syncedSession.commit(comparedTo: { immutableSettledTask }) { _ in }
        #expect(renamed.title == "Renamed")
        syncedSession.tinyLanguage = "en"
        #expect(syncedSession.preflightBlockReason == TinyASRError.missingPack.localizedDescription)

        syncedSession.transcriptionProvider = .whisperKit
        let switched = try await syncedSession.commit(comparedTo: { immutableSettledTask }) { _ in }
        #expect(switched.parameters.transcription == .whisperKitBaseline)

        // The same settled-task preservation applies to Apple Speech without requiring local assets.
        let appleParams = TaskParameters(transcription: TranscriptionSettings(
            provider: .appleSpeech, modelID: TranscriptionSettings.appleSpeechModelID,
            languageMode: .specified, languageCode: "zh-CN"
        ))
        var appleSettled = immutableSettledTask
        try appleSettled.updateParameters(appleParams)
        let immutableAppleSettled = appleSettled
        let appleSynced = TaskConfigurationSession(task: immutableAppleSettled)
        #expect(appleSynced.preflightBlockReason == nil)
        appleSynced.draftTitle = "Apple Renamed"
        let appleRenamed = try await appleSynced.commit(comparedTo: { immutableAppleSettled }) { _ in }
        #expect(appleRenamed.title == "Apple Renamed")
        appleSynced.speechLanguage = "ja-JP"
        #expect(appleSynced.preflightBlockReason != nil)

        for code in ["no-Bokmål", "no-Nynorsk", "ku-Kurmanji", "ku-Sorani"] {
            #expect(LanguagePicker.name(code) != code)
        }
    }

    @Test func failedSaveRetainsParametersAndManualSubtitlesForRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var cue = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 1000, sourceText: "Manual source")
        cue.translation = .succeeded(text: "人工译文", sourceRevision: cue.sourceRevision)
        let item = TaskMediaItem(title: "Edited", kind: .audio, source: .unassociated, cues: [cue])
        let task = ProcessingTask(title: "Before", items: [item])
        let library = TaskLibrary(tasksDirectory: root)
        try library.save(task)
        let session = TaskConfigurationSession(task: task)
        session.draftTitle = "After"
        session.modelID = "openai_whisper-tiny"
        let file = library.defaultURL(for: task.id)
        let backup = root.appendingPathComponent("last-saved")
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) {
            try await session.commit(comparedTo: { task }) { try library.save($0) }
        }
        #expect(library.task(for: task.id) == task)
        #expect(session.draftTitle == "After" && session.modelID == "openai_whisper-tiny")
        #expect(!session.isSaving && session.existingItems == [item])
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)
        let saved = try await session.commit(comparedTo: { task }) { try library.save($0) }
        let reopened = try TaskDocumentCodec.decode(Data(contentsOf: file))
        #expect(reopened == saved)
        #expect(reopened.title == "After" && reopened.parameters.transcription.modelID == session.modelID)
        #expect(reopened.items == [item])
    }

    @Test func nativeMediaPreparationPersistsAccessAndIsolatesBrokenInput() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = ManagedMediaStore(applicationSupport: root)
        let url = try managed.createLeasedContainer().url.appending(path: "speech.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
        buffer.frameLength = buffer.frameCapacity
        try #require(buffer.floatChannelData?[0]).update(repeating: 0.125, count: Int(buffer.frameLength))
        try autoreleasepool {
            let writer = try AVAudioFile(forWriting: url, settings: format.settings)
            try writer.write(from: buffer)
        }
        let broken = root.appendingPathComponent("broken.mp4")
        try Data().write(to: broken)
        let task = ProcessingTask(title: "Prepare media")
        let library = TaskLibrary(tasksDirectory: root.appendingPathComponent("tasks"))
        let mediaStore = LocalMediaStore(directory: root.appendingPathComponent("associations"), managedMedia: managed)
        let session = TaskConfigurationSession(task: task, mediaStore: mediaStore, managedMedia: managed)
        session.importMedia([.init(url: url, lease: managed.acquireLease(for: url)), .init(url: broken)])
        while session.isInspecting { try await Task.sleep(for: .milliseconds(10)) }
        let candidate = try #require(session.candidates.first)
        #expect(managed.isContainerActive(url))
        let saved = try await session.commit(comparedTo: { task }) { prepared in
            session.removeCandidate(candidate)
            try library.save(prepared)
        }
        session.releaseScopedResources()
        #expect(!managed.isContainerActive(url))
        #expect(FileManager.default.fileExists(atPath: url.path))
        let item = try #require(saved.items.first)
        let identity = try #require(item.media)
        let bookmark = try #require(try await mediaStore.resolve(mediaID: item.id, identity: identity))
        #expect(bookmark.url.resolvingSymlinksInPath() == url.resolvingSymlinksInPath())
        #expect(identity.durationMilliseconds == 1000 && identity.audioTrackID == 1)
        #expect(saved.items.count == 2 && saved.items[1].media == nil)
        guard case .failed(let reason) = saved.items[1].status else { Issue.record("Broken input became usable"); return }
        #expect(!reason.isEmpty)
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id))) == saved)
    }

    @Test func editDuringLanguagePreparationCannotBeOverwritten() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let task = ProcessingTask(title: "Original")
        let library = TaskLibrary(tasksDirectory: root)
        try library.save(task)
        let session = TaskConfigurationSession(task: task, prepareLanguages: { _, _ in
            var edited = task
            edited.title = "Newer edit"
            try library.save(edited)
        })
        session.translates = true
        session.translationEngine = .apple
        await #expect(throws: TaskValidationError.taskChanged) {
            try await session.commit(comparedTo: { library.task(for: task.id)! }) { try library.save($0) }
        }
        #expect(!session.isSaving && session.translates)
        #expect(try TaskDocumentCodec.decode(Data(contentsOf: library.defaultURL(for: task.id))).title == "Newer edit")
    }

    @Test func transcriptionPromptAndTranslationOptionsPersistAndClearForAppleSpeech() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let serviceStore = TranslationServiceStore(storageURL: root.appendingPathComponent("services.json"),
                                                   vault: MemoryCredentialVault(), autoLoad: false)
        let service = TranslationServiceConfig(name: "LLM", baseURL: URL(string: "https://api.example/v1")!,
            modelID: "gpt-4o", useJSONObjectFormat: true, enableContextBrief: true)
        try await serviceStore.addOrUpdate(service, apiKey: "secret")

        let task = ProcessingTask(items: [.init(title: "Audio", kind: .audio, source: .unassociated)])
        let session = TaskConfigurationSession(task: task, serviceStore: serviceStore)
        session.transcriptionPrompt = "  Voxline, WhisperKit  "
        session.translates = true
        session.translationEngine = .api
        session.selectedServiceID = service.id
        session.translationModel = service.modelID
        session.translationUseJSONObjectFormat = true
        session.translationEnableContextBrief = true

        let saved = try await session.commit(comparedTo: { task }) { _ in }
        #expect(saved.parameters.transcription.prompt == "Voxline, WhisperKit")
        #expect(saved.parameters.translation?.api?.useJSONObjectFormat == true)
        #expect(saved.parameters.translation?.api?.enableContextBrief == true)

        // Switching to Apple Speech drops prompt so validation succeeds without stale terms.
        let appleSession = TaskConfigurationSession(task: saved, serviceStore: serviceStore)
        #expect(appleSession.transcriptionPrompt == "Voxline, WhisperKit")
        appleSession.transcriptionProvider = .appleSpeech
        appleSession.speechLanguages = ["en-US"]
        appleSession.speechLanguage = "en-US"
        appleSession.speechAssetsReady = true
        let appleSaved = try await appleSession.commit(comparedTo: { saved }) { _ in }
        #expect(appleSaved.parameters.transcription.provider == .appleSpeech)
        #expect(appleSaved.parameters.transcription.prompt == nil)
    }
}

private actor MemoryCredentialVault: TranslationCredentialVault {
    private var values: [UUID: String] = [:]
    func read(serviceID: UUID) -> String? { values[serviceID] }
    func contains(serviceID: UUID) -> Bool { values[serviceID] != nil }
    func write(_ key: String?, serviceID: UUID) throws { values[serviceID] = key }
}
