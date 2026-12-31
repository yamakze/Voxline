import Foundation
import Observation
import VoxlineCore
import VoxlineMedia
import VoxlineTinyASR
import VoxlineTranslation

/// Task preparation owns its draft and media operations; platform views supply the save boundary.
@Observable @MainActor
final class TaskConfigurationSession {
    var draftTitle: String
    var transcriptionProvider: TranscriptionSettings.Provider
    var tinyLanguage: String
    var speechLanguages: [String] = []
    var speechLanguage: String {
        didSet { if speechLanguage != oldValue { speechAssetsReady = false } }
    }
    var speechLanguageUnavailable: Bool {
        speechLanguages.isEmpty || (!speechLanguage.isEmpty && !speechLanguages.contains(speechLanguage))
    }
    var speechAssetsReady = false
    var selectedCloudServiceID: UUID?
    var modelID: String
    var languageMode: TranscriptionSettings.LanguageMode
    var languageCode: String
    var transcriptionPrompt: String
    enum TranslationEngineChoice { case api, apple }
    var translationEngine: TranslationEngineChoice
    var appleSourceLanguage: String
    var appleBatchSize: Int
    var translates: Bool
    var selectedServiceID: UUID?
    var translationModel: String
    var targetLanguage: String
    var translationBatchSize: Int
    var translationSystemPrompt: String
    var translationUseJSONObjectFormat: Bool
    var translationEnableContextBrief: Bool
    private var editedGlossaryLanguages: Set<String> = []

    private let glossaryStore: CommonGlossaryStore

    func commonGlossary() throws -> [TranslationGlossaryEntry] {
        try glossaryStore.terms(for: targetLanguage)
    }

    func saveCommonGlossary(_ terms: [TranslationGlossaryEntry]) throws {
        try glossaryStore.save(terms, for: targetLanguage)
        editedGlossaryLanguages.insert(targetLanguage)
    }

    var existingItems: [TaskMediaItem]
    var candidates: [ImportCandidate] = []
    private(set) var isInspecting = false
    private(set) var isSaving = false
    var errorMessage: String?
    let originalTask: ProcessingTask
    private let inspector: MediaInspector
    private let mediaStore: LocalMediaStore
    private let managedMedia: ManagedMediaStore
    let serviceStore: TranslationServiceStore
    let cloudStore: CloudTranscriptionServiceStore
    let tinyASR: TinyASRModelManager
    private let prepareLanguages: (String, String) async throws -> Void
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var scopedURLs: [URL] = []

    init(task value: ProcessingTask, inspector: MediaInspector = .shared,
         mediaStore: LocalMediaStore = .shared, managedMedia: ManagedMediaStore = .shared,
         serviceStore: TranslationServiceStore = .shared,
         cloudStore: CloudTranscriptionServiceStore = .shared,
         tinyASR: TinyASRModelManager = .shared,
         glossaryStore: CommonGlossaryStore = .shared,
         prepareLanguages: @escaping (String, String) async throws -> Void = { source, target in
             _ = try await AppleTranslationCoordinator.languagePair(sourceID: source, targetID: target)
         }) {
        self.glossaryStore = glossaryStore
        self.inspector = inspector
        self.mediaStore = mediaStore
        self.managedMedia = managedMedia
        self.serviceStore = serviceStore
        self.cloudStore = cloudStore
        self.tinyASR = tinyASR
        self.prepareLanguages = prepareLanguages
        originalTask = value
        draftTitle = value.title
        transcriptionProvider = value.parameters.transcription.provider
        selectedCloudServiceID = value.parameters.transcription.cloud?.serviceID
        modelID = value.parameters.transcription.provider == .whisperKit
            ? value.parameters.transcription.modelID : TranscriptionSettings.whisperKitBaseline.modelID
        let speech = value.parameters.transcription.provider == .appleSpeech
        speechLanguage = speech ? value.parameters.transcription.languageCode ?? "" : ""
        let tiny = value.parameters.transcription.provider == .tinyASR
        tinyLanguage = tiny ? value.parameters.transcription.languageCode ?? "" : ""
        languageMode = speech || tiny ? .automatic : value.parameters.transcription.languageMode
        languageCode = speech || tiny ? "en" : value.parameters.transcription.languageCode ?? "en"
        transcriptionPrompt = speech || tiny ? "" : value.parameters.transcription.prompt ?? ""
        if case .appleTranslation(let source) = value.parameters.translation?.engine {
            translationEngine = .apple
            appleSourceLanguage = source
            appleBatchSize = value.parameters.translation?.batchSize ?? TranslationSettings.defaultBatchSize
        } else {
            translationEngine = .api
            appleSourceLanguage = "en"
            appleBatchSize = TranslationSettings.defaultBatchSize
        }
        translates = value.parameters.translation != nil
        selectedServiceID = value.parameters.translation?.api?.serviceID
        translationModel = value.parameters.translation?.api?.modelID ?? "gpt-4o-mini"
        targetLanguage = value.parameters.translation?.targetLanguage ?? "zh-Hans"
        translationBatchSize = value.parameters.translation?.batchSize ?? TranslationSettings.defaultBatchSize
        translationSystemPrompt = value.parameters.translation?.api?.systemPrompt ?? TranslationSettings.defaultSystemPrompt
        translationUseJSONObjectFormat = value.parameters.translation?.api?.useJSONObjectFormat ?? false
        translationEnableContextBrief = value.parameters.translation?.api?.enableContextBrief ?? false
        existingItems = value.items
    }

    struct ImportCandidate: Identifiable {
        let id = UUID()
        let url: URL
        let kind: TaskMediaKind
        let displayTitle: String?
        var isManaged: Bool { lease != nil }
        let lease: ManagedMediaLease?
        var inspection: MediaInspection?
        var trackID: Int32?
        var subtitle: SubtitleImportSelection?
        var error: String?
    }

    func cancelImport() { importTask?.cancel() }

    func removeCandidate(_ candidate: ImportCandidate) {
        guard !isSaving else { return }
        candidate.lease?.release()
        candidates.removeAll { $0.id == candidate.id }
        if candidate.isManaged { managedMedia.discard([candidate.url]) }
    }

    func releaseScopedResources() {
        for candidate in candidates { candidate.lease?.release() }
        managedMedia.discard(candidates.filter(\.isManaged).map(\.url))
        candidates.removeAll()
        for url in scopedURLs { url.stopAccessingSecurityScopedResource() }
        scopedURLs.removeAll()
    }

    var requiresSpeechRecognition: Bool {
        if existingItems.isEmpty && candidates.isEmpty { return true }
        return existingItems.contains { $0.importedSubtitleOrigin == nil } ||
            candidates.contains { $0.error == nil && $0.subtitle == nil }
    }

    var validMediaCount: Int { existingItems.count + candidates.count { $0.error == nil } }

    var frozenCloud: CloudTranscriptionConfiguration? {
        originalTask.parameters.transcription.cloud.flatMap { $0.serviceID == selectedCloudServiceID ? $0 : nil }
    }

    var cloudService: CloudTranscriptionServiceConfig? { cloudStore.services.first { $0.id == selectedCloudServiceID } }
    private var cloudLanguage: String? {
        languageMode == .specified ? languageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : nil
    }

    private func requiresLocalAssets(language: String) -> Bool {
        let saved = originalTask.parameters.transcription
        guard saved.provider == transcriptionProvider, saved.languageCode == language, !existingItems.isEmpty else { return true }
        return existingItems.contains { $0.importedSubtitleOrigin == nil && !$0.hasSourceSubtitles } ||
            candidates.contains { $0.error == nil && $0.subtitle == nil }
    }

    var preflightBlockReason: String? {
        if validMediaCount == 0 {
            return String(localized: "请先添加音视频。", bundle: appLocalizationBundle)
        }
        for candidate in candidates where candidate.error == nil {
            if candidate.inspection != nil && candidate.trackID == nil {
                return String(localized: "媒体“\(candidate.url.lastPathComponent)”尚未选择音轨。", bundle: appLocalizationBundle)
            }
        }
        if transcriptionProvider == .tinyASR && requiresSpeechRecognition && requiresLocalAssets(language: tinyLanguage) {
            guard let pack = TinyASRPack.pack(for: tinyLanguage) else { return L("请选择原文语言") }
            if !tinyASR.installed.contains(pack.id) { return TinyASRError.missingPack.localizedDescription }
        }
        if transcriptionProvider == .appleSpeech && !speechAssetsReady && requiresSpeechRecognition && requiresLocalAssets(language: speechLanguage) {
            if speechLanguageUnavailable {
                return AppleSpeechError.unavailable.localizedDescription
            }
            if speechLanguage.isEmpty { return L("请选择原文语言") }
            return AppleSpeechError.missingAssets.localizedDescription
        }
        if transcriptionProvider == .openAICompatible && frozenCloud == nil && requiresSpeechRecognition {
            if cloudStore.isLoading || cloudStore.isSaving { return L("云端转写服务配置正在读取或保存。") }
            if let error = cloudStore.errorMessage { return error }
            guard let cloudService else { return L("开启云端转写需选择已配置的转写服务。") }
            do { _ = try cloudService.settings(languageCode: cloudLanguage, prompt: transcriptionPrompt) }
            catch { return error.localizedDescription }
        }
        if translates && translationEngine == .api {
            if serviceStore.isLoading || serviceStore.isSaving { return String(localized: "翻译服务配置正在读取或保存。", bundle: appLocalizationBundle) }
            if let error = serviceStore.errorMessage { return error }
            if selectedServiceID == nil || serviceStore.services.isEmpty {
                return String(localized: "开启翻译时需选择已配置的翻译服务。", bundle: appLocalizationBundle)
            }
            if translationModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return String(localized: "翻译模型名称不能为空。", bundle: appLocalizationBundle)
            }
        }
        return nil
    }

    func commit(comparedTo currentTask: () -> ProcessingTask,
                discardingTranslations: Bool = false,
                onCommit: (ProcessingTask) throws -> Void) async throws -> ProcessingTask {
        try Task.checkCancellation()
        guard !isSaving, !isInspecting else { throw TaskConfigurationError.importInProgress }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        let transcription: TranscriptionSettings
        if !requiresSpeechRecognition {
            transcription = originalTask.parameters.transcription
        } else if transcriptionProvider == .tinyASR {
            guard let pack = TinyASRPack.pack(for: tinyLanguage) else { throw DomainValidationError.invalidSourceLanguage }
            if requiresLocalAssets(language: tinyLanguage) {
                guard await tinyASR.store.installed(pack) else { throw TinyASRError.missingPack }
            }
            transcription = TranscriptionSettings(provider: .tinyASR, modelID: TranscriptionSettings.tinyASRModelID,
                                                  languageMode: .specified, languageCode: tinyLanguage)
        } else if transcriptionProvider == .appleSpeech {
            guard !speechLanguage.isEmpty, speechAssetsReady || !requiresLocalAssets(language: speechLanguage) else {
                throw AppleSpeechError.missingAssets
            }
            transcription = TranscriptionSettings(provider: .appleSpeech, modelID: TranscriptionSettings.appleSpeechModelID,
                                                  languageMode: .specified, languageCode: speechLanguage)
        } else if transcriptionProvider == .whisperKit {
            transcription = TranscriptionSettings(provider: .whisperKit, modelID: modelID, languageMode: languageMode,
                                                  languageCode: languageMode == .specified ? languageCode : nil,
                                                  prompt: transcriptionPrompt)
        } else if let frozenCloud {
            transcription = TranscriptionSettings(provider: .openAICompatible, modelID: originalTask.parameters.transcription.modelID,
                                                  languageMode: languageMode, languageCode: cloudLanguage,
                                                  prompt: transcriptionPrompt, cloud: frozenCloud)
        } else {
            guard let cloudService else { throw CloudTranscriptionError.unconfiguredService }
            transcription = try cloudService.settings(languageCode: cloudLanguage, prompt: transcriptionPrompt)
        }

        var translation: TranslationSettings?
        if translates && translationEngine == .apple {
            try await prepareLanguages(appleSourceLanguage, targetLanguage)
            translation = try TranslationSettings(appleSourceLanguage: appleSourceLanguage,
                                                  targetLanguage: targetLanguage, batchSize: appleBatchSize)
        } else if translates {
            guard let serviceID = selectedServiceID,
                  let service = serviceStore.services.first(where: { $0.id == serviceID }) else {
                throw TaskValidationError.unconfiguredTranslationService
            }
            let original = originalTask.parameters.translation
            let keepSnapshot = !originalTask.items.isEmpty && original?.api != nil && original?.targetLanguage == targetLanguage &&
                !editedGlossaryLanguages.contains(targetLanguage)
            let terms = keepSnapshot ? (original?.api?.commonGlossary ?? []) : try commonGlossary()
            translation = try TranslationSettings(
                baseURL: service.baseURL,
                modelID: translationModel,
                targetLanguage: targetLanguage,
                serviceID: serviceID,
                batchSize: translationBatchSize, systemPrompt: translationSystemPrompt,
                useJSONObjectFormat: translationUseJSONObjectFormat,
                enableContextBrief: translationEnableContextBrief, commonGlossary: terms
            )
        }

        var updated = originalTask
        updated.title = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if updated.title.isEmpty { updated.title = String(localized: "未命名任务", bundle: appLocalizationBundle) }

        updated.items = existingItems
        try updated.updateParameters(TaskParameters(transcription: transcription, translation: translation),
                                     discardingTranslations: discardingTranslations)

        for candidate in candidates {
            try Task.checkCancellation()
            let title = candidate.displayTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = title.flatMap { $0.isEmpty ? nil : $0 } ?? candidate.url.deletingPathExtension().lastPathComponent
            var item = TaskMediaItem(id: candidate.id, title: resolvedTitle,
                                     kind: candidate.kind, source: .localFile(fileName: candidate.url.lastPathComponent))
            if let failure = candidate.error {
                item.status = .failed(reason: failure)
            } else {
                guard let inspection = candidate.inspection, let trackID = candidate.trackID else {
                    throw TaskConfigurationError.missingTrack(candidate.url.lastPathComponent)
                }
                let access = !scopedURLs.contains(candidate.url) && candidate.url.startAccessingSecurityScopedResource()
                defer { if access { candidate.url.stopAccessingSecurityScopedResource() } }
                do {
                    let identity = try await inspector.confirm(inspection, audioTrackID: trackID)
                    try await mediaStore.save(mediaID: item.id, identity: identity, url: candidate.url)
                    try item.associateMedia(identity)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    item.status = .failed(reason: error.localizedDescription)
                }
            }
            updated.items.append(item)
            if item.media != nil, let selection = candidate.subtitle {
                try updated.importOriginalSubtitles(mediaID: item.id, entries: selection.entries,
                                                    origin: selection.origin, comparedTo: item)
            }
        }
        try Task.checkCancellation()
        guard currentTask() == originalTask else { throw TaskValidationError.taskChanged }
        try updated.validate()
        try onCommit(updated)
        let associated = Set(updated.items.filter { $0.media != nil }.map(\.id))
        for candidate in candidates { candidate.lease?.release() }
        managedMedia.discard(candidates.filter { $0.isManaged && !associated.contains($0.id) }.map(\.url))
        candidates.removeAll()
        return updated
    }

    func importMedia(_ sources: [MediaImportSource]) {
        guard importTask == nil, !isSaving else {
            managedMedia.discard(sources.filter(\.isManaged).map(\.url))
            errorMessage = TaskConfigurationError.importInProgress.localizedDescription
            return
        }
        isInspecting = true
        importTask = Task {
            defer { isInspecting = false; importTask = nil }

            var seen = Set(candidates.map(\.url))
            let first = candidates.count
            for source in sources where seen.insert(source.url).inserted {
                let url = source.url
                if Task.isCancelled {
                    if source.isManaged { managedMedia.discard([url]) }
                    continue
                }
                let access = url.startAccessingSecurityScopedResource()
                if access { scopedURLs.append(url) }

                let kind: TaskMediaKind
                do { kind = try MediaInspector.kind(of: url) }
                catch {
                    if source.isManaged { managedMedia.discard([url]) }
                    errorMessage = "\(url.lastPathComponent)：\(error.localizedDescription)"
                    continue
                }
                let candidate = ImportCandidate(url: url, kind: kind, displayTitle: source.title,
                                                lease: source.lease, subtitle: source.subtitle)
                candidates.append(candidate)
            }
            let language: String? = switch transcriptionProvider {
            case .tinyASR: tinyLanguage.isEmpty ? nil : tinyLanguage
            case .appleSpeech: speechLanguage.isEmpty ? nil : speechLanguage
            case .whisperKit, .openAICompatible: languageMode == .specified ? languageCode : nil
            }
            await withTaskGroup(of: (UUID, Result<(MediaInspection, SubtitleImportSelection?), Error>).self) { group in
                var inFlight = 0
                @MainActor func applyInspection(_ result: (UUID, Result<(MediaInspection, SubtitleImportSelection?), Error>)?) {
                    guard let (id, outcome) = result, !Task.isCancelled,
                          let idx = candidates.firstIndex(where: { $0.id == id }) else { return }
                    switch outcome {
                    case .success(let (inspection, subtitle)):
                        candidates[idx].inspection = inspection
                        candidates[idx].trackID = inspection.selectedAudioTrack()
                        if candidates[idx].subtitle == nil { candidates[idx].subtitle = subtitle }
                    case .failure(let error): candidates[idx].error = error.localizedDescription
                    }
                }
                for candidate in candidates.dropFirst(first) {
                    if inFlight == 3 { applyInspection(await group.next()) } else { inFlight += 1 }
                    guard !Task.isCancelled else { return }
                    let hasPreloadedSubtitle = candidate.subtitle != nil
                    group.addTask { [inspector] in
                        do {
                            let inspection = try await inspector.inspect(candidate.url)
                            var subtitle: SubtitleImportSelection?
                            if candidate.kind == .video && !hasPreloadedSubtitle {
                                // Automatic subtitle discovery is optional. Unreadable tracks fall back to ASR.
                                subtitle = try? await SubtitleImportReader.shared.automaticSelection(in: candidate.url,
                                    preferredLanguage: language ?? inspection.audioTracks.first?.language)
                            }
                            try Task.checkCancellation()
                            return (candidate.id, .success((inspection, subtitle)))
                        } catch { return (candidate.id, .failure(error)) }
                    }
                }
                for await result in group { applyInspection(result) }
            }
        }
    }
}

enum TaskConfigurationError: LocalizedError {
    case missingTrack(String), importInProgress
    var errorDescription: String? {
        switch self {
        case .missingTrack(let name): String(localized: "\(name)：请先选择转写音轨。", bundle: appLocalizationBundle)
        case .importInProgress: String(localized: "正在读取媒体，请稍后再试。", bundle: appLocalizationBundle)
        }
    }
}
