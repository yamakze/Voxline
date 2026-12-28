import Foundation

/// Minimal structural diff between two validated snapshots of the same task.
/// Structural mutations (adding/removing media items, deleting/splitting/merging/importing cues)
/// return `nil` from `diff(from:to:)` so callers persist a clean full snapshot instead.
public struct TaskDocumentDelta: Encodable, DecodableWithConfiguration, Equatable, Sendable {
    public struct IndexedCue: Codable, Equatable, Sendable {
        public let index: Int
        public let cue: SubtitleCue
    }

    public enum CueDelta: Codable, Equatable, Sendable {
        case unchanged
        case updated([IndexedCue])
        case appended([SubtitleCue])
    }

    public struct ItemDelta: Encodable, DecodableWithConfiguration, Equatable, Sendable {
        public let id: UUID
        public let title: String
        public let kind: TaskMediaKind
        public let source: TaskMediaSource
        public let status: TaskMediaStatus
        public let translationBrief: TranslationBrief?
        public let checkpoint: MediaProcessingCheckpoint?
        public let importedSubtitleOrigin: ImportedSubtitleOrigin?
        public let unmatchedTranslationEntries: [SubtitleImportEntry]?
        public let cues: CueDelta

        private enum CodingKeys: String, CodingKey {
            case id, title, kind, source, status, translationBrief, checkpoint
            case importedSubtitleOrigin, unmatchedTranslationEntries, cues
        }

        public init(from decoder: any Decoder, configuration: TaskParameters) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(UUID.self, forKey: .id)
            title = try values.decode(String.self, forKey: .title)
            kind = try values.decode(TaskMediaKind.self, forKey: .kind)
            source = try values.decode(TaskMediaSource.self, forKey: .source)
            status = try values.decode(TaskMediaStatus.self, forKey: .status)
            translationBrief = try values.decodeIfPresent(TranslationBrief.self, forKey: .translationBrief)
            checkpoint = try values.decodeIfPresent(MediaProcessingCheckpoint.self, forKey: .checkpoint, configuration: configuration)
            importedSubtitleOrigin = try values.decodeIfPresent(ImportedSubtitleOrigin.self, forKey: .importedSubtitleOrigin)
            unmatchedTranslationEntries = try values.decodeIfPresent([SubtitleImportEntry].self, forKey: .unmatchedTranslationEntries)
            cues = try values.decode(CueDelta.self, forKey: .cues)
        }

        init(item: TaskMediaItem, cues: CueDelta) {
            id = item.id
            title = item.title
            kind = item.kind
            source = item.source
            status = item.status
            translationBrief = item.translationBrief
            checkpoint = item.checkpoint
            importedSubtitleOrigin = item.importedSubtitleOrigin
            unmatchedTranslationEntries = item.unmatchedTranslationEntries
            self.cues = cues
        }
    }

    public let title: String?
    public let parameters: TaskParameters?
    public let startedAt: Date?
    public let startedAtChanged: Bool
    public let items: [ItemDelta]

    public var isEmpty: Bool {
        title == nil && parameters == nil && !startedAtChanged && items.isEmpty
    }

    private enum CodingKeys: String, CodingKey {
        case title, parameters, startedAt, startedAtChanged, items
    }

    public init(from decoder: any Decoder, configuration: TaskParameters) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = try values.decodeIfPresent(String.self, forKey: .title)
        parameters = try values.decodeIfPresent(TaskParameters.self, forKey: .parameters)
        startedAt = try values.decodeIfPresent(Date.self, forKey: .startedAt)
        startedAtChanged = try values.decodeIfPresent(Bool.self, forKey: .startedAtChanged) ?? false
        let effectiveParameters = parameters ?? configuration
        items = try values.decode([ItemDelta].self, forKey: .items, configuration: effectiveParameters)
    }

    private init(title: String?, parameters: TaskParameters?, startedAt: Date?, startedAtChanged: Bool, items: [ItemDelta]) {
        self.title = title
        self.parameters = parameters
        self.startedAt = startedAt
        self.startedAtChanged = startedAtChanged
        self.items = items
    }

    public static func diff(from before: ProcessingTask, to after: ProcessingTask) -> TaskDocumentDelta? {
        guard before.id == after.id, before.items.count == after.items.count else { return nil }
        var itemDeltas = [ItemDelta]()
        for index in before.items.indices {
            let old = before.items[index]
            let next = after.items[index]
            guard old.id == next.id, old.kind == next.kind else { return nil }
            if old == next { continue }
            guard let cueDelta = diffCues(from: old.cues, to: next.cues) else { return nil }
            itemDeltas.append(ItemDelta(item: next, cues: cueDelta))
        }
        return TaskDocumentDelta(
            title: before.title == after.title ? nil : after.title,
            parameters: before.parameters == after.parameters ? nil : after.parameters,
            startedAt: before.startedAt == after.startedAt ? nil : after.startedAt,
            startedAtChanged: before.startedAt != after.startedAt,
            items: itemDeltas
        )
    }

    private static func diffCues(from before: [SubtitleCue], to after: [SubtitleCue]) -> CueDelta? {
        if before.count == after.count {
            var changed = [IndexedCue]()
            let limit = max(256, after.count / 4)
            for index in before.indices {
                let old = before[index]
                let next = after[index]
                guard old.id == next.id else { return nil }
                if old != next {
                    changed.append(IndexedCue(index: index, cue: next))
                    if changed.count > limit { return nil }
                }
            }
            return changed.isEmpty ? .unchanged : .updated(changed)
        }
        if after.count > before.count {
            for index in before.indices where before[index] != after[index] {
                return nil
            }
            return .appended(Array(after[before.count...]))
        }
        return nil
    }

    public func apply(to task: inout ProcessingTask) throws {
        if let title { task.title = title }
        if let parameters { task.parameters = parameters }
        if startedAtChanged { task.startedAt = startedAt }
        for itemDelta in items {
            guard let index = task.items.firstIndex(where: { $0.id == itemDelta.id }) else {
                throw CheckpointError.unknownWork
            }
            var item = task.items[index]
            item.title = itemDelta.title
            item.source = itemDelta.source
            item.status = itemDelta.status
            item.translationBrief = itemDelta.translationBrief
            item.checkpoint = itemDelta.checkpoint
            item.importedSubtitleOrigin = itemDelta.importedSubtitleOrigin
            item.unmatchedTranslationEntries = itemDelta.unmatchedTranslationEntries
            switch itemDelta.cues {
            case .unchanged:
                break
            case .updated(let updates):
                for update in updates {
                    guard item.cues.indices.contains(update.index),
                          item.cues[update.index].id == update.cue.id else {
                        throw CheckpointError.invalidRecord
                    }
                    item.cues[update.index] = update.cue
                }
            case .appended(let appended):
                item.cues.append(contentsOf: appended)
            }
            task.items[index] = item
        }
    }
}
