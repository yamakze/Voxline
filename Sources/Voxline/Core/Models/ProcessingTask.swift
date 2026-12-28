import Foundation

public struct ProcessingTask: Codable, Equatable, Identifiable, Sendable {
    public static let currentFormatVersion = 10
    public let formatVersion: Int
    public let id: UUID
    public var title: String
    public var items: [TaskMediaItem]
    public internal(set) var parameters: TaskParameters
    public internal(set) var startedAt: Date?

    public init(id: UUID = UUID(), title: String = String(localized: "未命名任务", bundle: voxlineLocalizationBundle), items: [TaskMediaItem] = [],
                parameters: TaskParameters = .baseline) {
        formatVersion = Self.currentFormatVersion
        self.id = id
        self.title = title
        self.items = items
        self.parameters = parameters
    }

    /// A recovery copy keeps media and immutable evidence IDs, but never claims a local worker.
    public func duplicated(title: String? = nil) throws -> ProcessingTask {
        var copy = ProcessingTask(title: title ?? self.title + String(localized: " 副本", bundle: voxlineLocalizationBundle), items: items, parameters: parameters)
        copy.startedAt = startedAt
        copy.interruptRunningItems()
        try copy.validate()
        return copy
    }

    private enum CodingKeys: String, CodingKey { case formatVersion, id, title, items, parameters, startedAt }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decode(Int.self, forKey: .formatVersion)
        guard version == Self.currentFormatVersion else {
            throw DomainValidationError.unsupportedVersion(version)
        }
        formatVersion = Self.currentFormatVersion
        id = try values.decode(UUID.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        parameters = try values.decode(TaskParameters.self, forKey: .parameters)
        items = try values.decode([TaskMediaItem].self, forKey: .items, configuration: parameters)
        startedAt = try values.decodeIfPresent(Date.self, forKey: .startedAt)
    }

    /// Explicit edits retain ASR evidence; target changes require approval to replace translations.
    public mutating func updateParameters(_ parameters: TaskParameters, discardingTranslations: Bool = false) throws {
        guard !items.contains(where: { if case .running = $0.status { true } else { false } }) else {
            throw CheckpointError.workRunning
        }
        try parameters.validate()
        let translationChanged = parameters.translation != self.parameters.translation
        let targetChanged = parameters.translation?.targetLanguage != self.parameters.translation?.targetLanguage
        let replacesTranslations = targetChanged && parameters.translation != nil &&
            items.contains { $0.cues.contains { if case .succeeded = $0.translation { true } else { false } } }
        guard !replacesTranslations || discardingTranslations else {
            throw TaskValidationError.translationReplacementRequired
        }
        var updated = self
        updated.parameters = parameters
        for index in updated.items.indices {
            if replacesTranslations {
                for cueIndex in updated.items[index].cues.indices {
                    updated.items[index].cues[cueIndex].translation = .pending
                }
            }
            if targetChanged {
                updated.items[index].translationBrief = nil
            }
            guard var checkpoint = updated.items[index].checkpoint else { continue }
            if checkpoint.parameters.transcription != parameters.transcription { checkpoint.lockedLanguage = nil }
            checkpoint.parameters = parameters
            if translationChanged { checkpoint.translationBatches = [] }
            updated.items[index].checkpoint = checkpoint
            if translationChanged && updated.items[index].hasSourceSubtitles {
                let item = updated.items[index]
                updated.items[index].status = item.subtitleAvailability(translationEnabled: parameters.translation != nil)
            }
        }
        try updated.validate()
        self = updated
    }

    /// Record the first start; the executor snapshots the current parameters for each run.
    public mutating func recordStart(at date: Date = Date()) throws {
        guard startedAt == nil else { throw TaskValidationError.alreadyStarted }
        try validate()
        guard !items.isEmpty else { throw TaskValidationError.noMedia }
        var hasReadyMedia = false
        for item in items {
            if case .failed = item.status { continue }
            if item.status == .cancelled { continue }
            guard item.media != nil else { throw TaskValidationError.unassociatedMedia(item.id) }
            hasReadyMedia = true
        }
        guard hasReadyMedia else { throw TaskValidationError.noReadyMedia }
        if let translation = parameters.translation, case .openAICompatible(let api) = translation.engine, api.serviceID == nil {
            throw TaskValidationError.unconfiguredTranslationService
        }
        startedAt = date
    }

    /// Opening a document does not reconnect a former executor; preserve its committed results.
    public mutating func interruptRunningItems() {
        for index in items.indices {
            if case .running(let stage) = items[index].status {
                items[index].status = .interrupted(stage: stage)
            }
            items[index].interruptCheckpointWork()
        }
    }

    public var status: ProcessingTaskStatus {
        if items.contains(where: { if case .running = $0.status { true } else { false } }) { return .running }
        if items.contains(where: { if case .interrupted = $0.status { true } else { false } }) { return .interrupted }
        if items.contains(where: { if case .translationPaused = $0.status { true } else { false } }) { return .translationPaused }
        if items.contains(where: { $0.status == .needsTranslation }) { return .needsTranslation }
        if items.isEmpty { return .draft }
        if items.contains(where: { $0.status == .pending }) { return startedAt == nil ? .draft : .queued }
        if items.allSatisfy({ $0.status == .completed }) { return .completed }
        let failed = items.contains { if case .failed = $0.status { true } else { false } }
        if failed { return items.contains(where: { $0.status == .completed }) ? .partiallyFailed : .failed }
        return .cancelled
    }

    public var completedCount: Int { items.count(where: { $0.status == .completed }) }
    public var failedCount: Int { items.count(where: { if case .failed = $0.status { true } else { false } }) }

    public func validate() throws {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TaskValidationError.emptyTitle
        }
        try parameters.validate()
        var identities = Set<UUID>()
        for item in items {
            guard identities.insert(item.id).inserted else { throw TaskValidationError.duplicateMedia(item.id) }
            try item.validate()
            if let checkpoint = item.checkpoint {
                guard startedAt != nil else { throw TaskValidationError.workBeforeStart(item.id) }
                guard checkpoint.parameters == parameters else { throw CheckpointError.incompatibleContext }
            }
            switch item.status {
            case .running, .interrupted, .completed, .translationPaused, .needsTranslation:
                guard startedAt != nil else { throw TaskValidationError.workBeforeStart(item.id) }
                guard item.media != nil else { throw TaskValidationError.unassociatedMedia(item.id) }
            case .pending, .failed, .cancelled: break
            }
        }
    }
}

public struct TaskParameters: Codable, Equatable, Sendable {
    public var transcription: TranscriptionSettings
    public var translation: TranslationSettings?

    public init(transcription: TranscriptionSettings, translation: TranslationSettings? = nil) {
        self.transcription = transcription
        self.translation = translation
    }

    public static let baseline = TaskParameters(transcription: .whisperKitBaseline)

    public func validate() throws {
        try transcription.validate()
        try translation?.validate()
    }
}

public enum SRTOutputKind: String, Codable, Sendable, Hashable {
    case source, translation, bilingual
}

public struct TaskMediaItem: Encodable, DecodableWithConfiguration, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var title: String
    public let kind: TaskMediaKind
    public internal(set) var source: TaskMediaSource
    public var media: MediaIdentity? {
        if case .associated(let identity) = source { return identity }
        return nil
    }
    public var status: TaskMediaStatus
    public var cues: [SubtitleCue]
    public var translationBrief: TranslationBrief?
    public internal(set) var checkpoint: MediaProcessingCheckpoint?
    public internal(set) var importedSubtitleOrigin: ImportedSubtitleOrigin?
    public internal(set) var unmatchedTranslationEntries: [SubtitleImportEntry]?

    public init(id: UUID = UUID(), title: String, kind: TaskMediaKind, source: TaskMediaSource,
                status: TaskMediaStatus = .pending, cues: [SubtitleCue] = [], translationBrief: TranslationBrief? = nil) {
        self.id = id
        self.title = title
        self.kind = kind
        self.source = source
        self.status = status
        self.cues = cues
        self.translationBrief = translationBrief
    }

    public init(from decoder: any Decoder, configuration: TaskParameters) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        kind = try values.decode(TaskMediaKind.self, forKey: .kind)
        source = try values.decode(TaskMediaSource.self, forKey: .source)
        status = try values.decode(TaskMediaStatus.self, forKey: .status)
        cues = try values.decode([SubtitleCue].self, forKey: .cues)
        translationBrief = try values.decodeIfPresent(TranslationBrief.self, forKey: .translationBrief)
        checkpoint = try values.decodeIfPresent(MediaProcessingCheckpoint.self, forKey: .checkpoint, configuration: configuration)
        importedSubtitleOrigin = try values.decodeIfPresent(ImportedSubtitleOrigin.self, forKey: .importedSubtitleOrigin)
        unmatchedTranslationEntries = try values.decodeIfPresent([SubtitleImportEntry].self, forKey: .unmatchedTranslationEntries)
    }

    public mutating func associateMedia(_ candidate: MediaIdentity) throws {
        try candidate.validate()
        guard !isProcessing else { throw CheckpointError.workRunning }
        var updated = self
        updated.source = .associated(candidate)
        if let existing = updated.checkpoint,
           !existing.media.matchesContent(of: candidate),
           updated.importedSubtitleOrigin == nil,
           !updated.hasSourceSubtitles {
            guard updated.cues.isEmpty, !existing.chunks.contains(where: \.isSettled) else {
                throw CheckpointError.existingResults
            }
            // Re-linking a different source or audio track before any chunk completes resets the empty checkpoint.
            updated.checkpoint = nil
            switch updated.status {
            case .failed, .interrupted, .cancelled: updated.status = .pending
            default: break
            }
        }
        try updated.validate()
        self = updated
    }

    /// Existing subtitles remain available for playback and editing.
    public var canResumeProcessing: Bool {
        media != nil && status != .completed && !(checkpoint == nil && !cues.isEmpty && importedSubtitleOrigin == nil)
    }

    public var hasCompletedTranscription: Bool {
        guard let checkpoint else { return false }
        return !checkpoint.chunks.isEmpty && checkpoint.extractionComplete && checkpoint.chunks.allSatisfy(\.isCompleted)
    }

    public var hasSourceSubtitles: Bool {
        checkpoint?.transcriptionSettled == true
    }

    public var effectiveBrief: TranslationBrief? {
        guard let settings = checkpoint?.parameters.translation, settings.supportsRevision else { return nil }
        return translationBrief ?? settings.initialBrief()
    }

    public var needsContextBrief: Bool {
        checkpoint?.parameters.translation?.api?.enableContextBrief == true && translationBrief == nil
    }

    public var supportsRevision: Bool { checkpoint?.parameters.translation?.supportsRevision == true }

    public var canRetranslate: Bool {
        checkpoint?.parameters.translation != nil && hasSourceSubtitles
    }

    public mutating func editSubtitle(comparedTo original: SubtitleCue, sourceText: String, translationText: String) throws {
        guard let index = cues.firstIndex(where: { $0.id == original.id }),
              cues[index].sourceText == original.sourceText,
              cues[index].sourceRevision == original.sourceRevision,
              cues[index].translation == original.translation else { throw CheckpointError.editedCue }
        var edited = cues[index]
        try edited.replaceSourceText(with: sourceText)
        let previousTranslation: String
        if case .succeeded(let text, _) = original.translation { previousTranslation = text }
        else { previousTranslation = "" }
        if translationText != previousTranslation {
            edited.translation = translationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? .pending : .succeeded(text: translationText, sourceRevision: edited.sourceRevision)
        }
        try edited.validate()
        cues[index] = edited
        updateProofreadingStatus()
    }

    internal mutating func updateProofreadingStatus() {
        guard status == .completed || status == .needsTranslation,
              let checkpoint, hasSourceSubtitles else { return }
        status = subtitleAvailability(translationEnabled: checkpoint.parameters.translation != nil)
    }

    internal func subtitleAvailability(translationEnabled: Bool) -> TaskMediaStatus {
        !translationEnabled || cues.allSatisfy(\.hasTranslation) ? .completed : .needsTranslation
    }

    var isProcessing: Bool {
        if case .running = status { return true }
        return false
    }

    public func validate() throws {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TaskValidationError.emptyMediaTitle(id)
        }
        switch source {
        case .unassociated: break
        case .associated(let identity): try identity.validate()
        case .localFile(let fileName):
            guard !fileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !fileName.contains("/"), !fileName.contains("\\") else {
                throw TaskValidationError.invalidSource(id)
            }
        }
        if importedSubtitleOrigin != nil, checkpoint == nil { throw CheckpointError.missingCheckpoint }
        try translationBrief?.validate()
        try SubtitleCue.validateTimeline(cues, within: nil)
        try checkpoint?.validate(media: media, cues: cues, status: status, subtitleOrigin: importedSubtitleOrigin)
        switch status {
        case .failed(let reason), .translationPaused(let reason):
            if reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw TaskValidationError.emptyFailureReason(id)
            }
        default: break
        }
    }
}

public enum TaskMediaKind: String, Codable, Sendable { case video, audio }

public enum TaskMediaSource: Codable, Equatable, Sendable {
    case unassociated
    case localFile(fileName: String)
    case associated(MediaIdentity)
}

public enum ProcessingStage: String, Codable, Sendable { case audioExtraction, transcription, translation }

public enum TaskMediaStatus: Codable, Equatable, Sendable {
    case pending, needsTranslation
    case running(stage: ProcessingStage)
    case completed
    case failed(reason: String)
    case cancelled
    case interrupted(stage: ProcessingStage)
    case translationPaused(reason: String)
}

public enum ProcessingTaskStatus: Sendable {
    case draft, queued, needsTranslation, running, interrupted, translationPaused, completed, partiallyFailed, failed, cancelled
}

public enum TaskValidationError: Error, LocalizedError, Equatable {
    case emptyTitle, taskChanged, translationReplacementRequired, alreadyStarted, noMedia, noReadyMedia, unconfiguredTranslationService
    case duplicateMedia(UUID), emptyMediaTitle(UUID), invalidSource(UUID), unassociatedMedia(UUID)
    case workBeforeStart(UUID), emptyFailureReason(UUID)

    public var errorDescription: String? {
        switch self {
        case .emptyTitle: String(localized: "任务名称不能为空。", bundle: voxlineLocalizationBundle)
        case .taskChanged: String(localized: "提交期间任务已改变，请重新打开任务准备。", bundle: voxlineLocalizationBundle)
        case .alreadyStarted: String(localized: "任务已经开始。", bundle: voxlineLocalizationBundle)
        case .translationReplacementRequired: String(localized: "目标语言已改变，需要确认清除现有译文；原文、时间与转写成果保持。", bundle: voxlineLocalizationBundle)
        case .noMedia: String(localized: "请先添加本地媒体。", bundle: voxlineLocalizationBundle)
        case .noReadyMedia: String(localized: "任务没有可开始的媒体，请修复失败条目或添加可用媒体。", bundle: voxlineLocalizationBundle)
        case .unconfiguredTranslationService: String(localized: "请为本次翻译选择已配置的本地服务。", bundle: voxlineLocalizationBundle)
        case .duplicateMedia: String(localized: "任务包含重复的媒体条目 ID。", bundle: voxlineLocalizationBundle)
        case .emptyMediaTitle: String(localized: "媒体名称不能为空。", bundle: voxlineLocalizationBundle)
        case .invalidSource: String(localized: "媒体来源与文件信息不一致。", bundle: voxlineLocalizationBundle)
        case .unassociatedMedia: String(localized: "请先关联媒体并选择音轨。", bundle: voxlineLocalizationBundle)
        case .workBeforeStart: String(localized: "未开始任务不能包含运行或已完成状态。", bundle: voxlineLocalizationBundle)
        case .emptyFailureReason: String(localized: "处理失败必须保留实际原因。", bundle: voxlineLocalizationBundle)
        }
    }
}

public extension ProcessingTask {
    @discardableResult
    mutating func useSpeechRecognition(mediaID: UUID, comparedTo original: TaskMediaItem) throws -> TaskMediaItem {
        guard let index = items.firstIndex(where: { $0.id == mediaID }), items[index] == original else { throw CheckpointError.editedCue }
        guard !items.contains(where: { if case .running = $0.status { true } else { false } }) else { throw CheckpointError.workRunning }
        var updated = self
        updated.items[index].cues = []
        updated.items[index].translationBrief = nil
        updated.items[index].checkpoint = nil
        updated.items[index].importedSubtitleOrigin = nil
        updated.items[index].unmatchedTranslationEntries = nil
        updated.items[index].status = .pending
        try updated.validate()
        self = updated
        return items[index]
    }

    @discardableResult
    mutating func importOriginalSubtitles(mediaID: UUID, entries: [SubtitleImportEntry], origin: ImportedSubtitleOrigin,
                                         comparedTo original: TaskMediaItem, replacingExisting: Bool = false) throws -> TaskMediaItem {
        guard let index = items.firstIndex(where: { $0.id == mediaID }), items[index] == original else { throw CheckpointError.editedCue }
        guard !items.contains(where: { if case .running = $0.status { true } else { false } }) else { throw CheckpointError.workRunning }
        guard original.cues.isEmpty || replacingExisting else { throw SubtitleImportError.replacementRequired }
        guard let media = original.media else { throw TaskValidationError.unassociatedMedia(mediaID) }
        guard !entries.isEmpty else { throw SubtitleImportError.emptyFile }
        var updated = self
        let sorted = entries.sorted { $0.startMilliseconds < $1.startMilliseconds }
        updated.items[index].cues = try SubtitleCue.clampedToMedia(sorted.map { try $0.cue() }, media: media)
        updated.items[index].translationBrief = nil
        updated.items[index].importedSubtitleOrigin = origin
        updated.items[index].unmatchedTranslationEntries = nil
        updated.items[index].checkpoint = .init(media: media, parameters: parameters, chunks: [], translationBatches: [])
        updated.items[index].status = updated.items[index].subtitleAvailability(translationEnabled: parameters.translation != nil)
        updated.startedAt = updated.startedAt ?? Date()
        try updated.validate()
        self = updated
        return items[index]
    }
}
