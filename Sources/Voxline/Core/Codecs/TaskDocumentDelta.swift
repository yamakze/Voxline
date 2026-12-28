import Foundation

/// Minimal structural diff between two validated snapshots of the same task.
/// Structural mutations (adding/removing media items, changing parameters/start time, or
/// deleting/splitting/merging/importing cues) return `nil` so callers persist a full snapshot.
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

    public enum ItemDelta: Encodable, DecodableWithConfiguration, Equatable, Sendable {
        case cues(id: UUID, status: TaskMediaStatus?, delta: CueDelta)
        case metadata(item: TaskMediaItem, cues: CueDelta)

        private enum CodingKeys: String, CodingKey { case id, status, item, cues }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .cues(let id, let status, let delta):
                try container.encode(id, forKey: .id)
                try container.encodeIfPresent(status, forKey: .status)
                try container.encode(delta, forKey: .cues)
            case .metadata(let item, let cues):
                try container.encode(item, forKey: .item)
                try container.encode(cues, forKey: .cues)
            }
        }

        public init(from decoder: any Decoder, configuration: TaskParameters) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let cues = try values.decode(CueDelta.self, forKey: .cues)
            if let item = try values.decodeIfPresent(TaskMediaItem.self, forKey: .item, configuration: configuration) {
                self = .metadata(item: item, cues: cues)
            } else {
                self = .cues(id: try values.decode(UUID.self, forKey: .id),
                             status: try values.decodeIfPresent(TaskMediaStatus.self, forKey: .status), delta: cues)
            }
        }
    }

    public let title: String?
    public let items: [ItemDelta]
    public var isEmpty: Bool { title == nil && items.isEmpty }

    private enum CodingKeys: String, CodingKey { case title, items }

    public init(from decoder: any Decoder, configuration: TaskParameters) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = try values.decodeIfPresent(String.self, forKey: .title)
        items = try values.decode([ItemDelta].self, forKey: .items, configuration: configuration)
    }

    private init(title: String?, items: [ItemDelta]) {
        self.title = title
        self.items = items
    }

    public static func diff(from before: ProcessingTask, to after: ProcessingTask) -> TaskDocumentDelta? {
        guard before.id == after.id, before.parameters == after.parameters,
              before.startedAt == after.startedAt, before.items.count == after.items.count else { return nil }
        var itemDeltas = [ItemDelta]()
        for index in before.items.indices {
            let old = before.items[index], next = after.items[index]
            guard old.id == next.id, old.kind == next.kind,
                  let cueDelta = diffCues(from: old.cues, to: next.cues) else { return nil }
            var strippedOld = old; strippedOld.cues = []; strippedOld.status = next.status
            var strippedNext = next; strippedNext.cues = []
            if strippedOld == strippedNext {
                if old.status == next.status, case .unchanged = cueDelta { continue }
                itemDeltas.append(.cues(id: next.id, status: old.status == next.status ? nil : next.status, delta: cueDelta))
            } else {
                itemDeltas.append(.metadata(item: strippedNext, cues: cueDelta))
            }
        }
        return TaskDocumentDelta(title: before.title == after.title ? nil : after.title, items: itemDeltas)
    }

    private static func diffCues(from before: [SubtitleCue], to after: [SubtitleCue]) -> CueDelta? {
        if before.count == after.count {
            var changed = [IndexedCue]()
            let limit = max(256, after.count / 4)
            for index in before.indices {
                guard before[index].id == after[index].id else { return nil }
                if before[index] != after[index] {
                    changed.append(IndexedCue(index: index, cue: after[index]))
                    if changed.count > limit { return nil }
                }
            }
            return changed.isEmpty ? .unchanged : .updated(changed)
        }
        guard after.count > before.count,
              before.indices.allSatisfy({ before[$0] == after[$0] }) else { return nil }
        return .appended(Array(after[before.count...]))
    }

    public func apply(to task: inout ProcessingTask) throws {
        if let title { task.title = title }
        for itemDelta in items {
            switch itemDelta {
            case .cues(let id, let status, let delta):
                guard let index = task.items.firstIndex(where: { $0.id == id }) else { throw CheckpointError.unknownWork }
                if let status { task.items[index].status = status }
                try Self.apply(delta, to: &task.items[index].cues)
            case .metadata(var item, let delta):
                guard let index = task.items.firstIndex(where: { $0.id == item.id }),
                      task.items[index].kind == item.kind else { throw CheckpointError.unknownWork }
                item.cues = task.items[index].cues
                try Self.apply(delta, to: &item.cues)
                task.items[index] = item
            }
        }
    }

    private static func apply(_ delta: CueDelta, to cues: inout [SubtitleCue]) throws {
        switch delta {
        case .unchanged: break
        case .updated(let updates):
            for update in updates {
                guard cues.indices.contains(update.index), cues[update.index].id == update.cue.id else {
                    throw CheckpointError.invalidRecord
                }
                cues[update.index] = update.cue
            }
        case .appended(let appended):
            cues.append(contentsOf: appended)
        }
    }
}
