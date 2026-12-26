import Foundation
import Observation
import VoxlineCore
import VoxlineMedia

/// A single copy per destination, retaining every candidate bookmark until a source is found.
@Observable @MainActor
final class OriginalMediaSync {
    private struct Source {
        let id: UUID
        let identity: MediaIdentity
    }

    private let mediaStore: LocalMediaStore
    private let inspector: MediaInspector
    private var pending: [URL: [Source]] = [:]
    private var order: [URL] = []
    private var active: URL?
    private var completed = 0
    private(set) var work: Task<Void, Error>?
    private(set) var failures: [URL: String] = [:]
    private(set) var unavailable: [URL: String] = [:]
    @ObservationIgnored var onCopied: ((URL) -> Void)?

    init(mediaStore: LocalMediaStore, inspector: MediaInspector) {
        self.mediaStore = mediaStore
        self.inspector = inspector
    }

    var progress: Double {
        Double(completed) / Double(max(1, completed + pending.count + (active == nil ? 0 : 1)))
    }

    var fingerprints: Set<String> {
        var values = Set(pending.keys.map { $0.deletingPathExtension().lastPathComponent })
        if let active { values.insert(active.deletingPathExtension().lastPathComponent) }
        return values
    }

    func clearIssues() {
        failures.removeAll()
        unavailable.removeAll()
    }

    func cancel() {
        pending.removeAll()
        order.removeAll()
        work?.cancel()
    }

    @discardableResult
    func enqueue(_ tasks: [ProcessingTask], folder: URL, presenter: SharedFolderPresenter?,
                 retry: Bool = false) -> Task<Void, Error> {
        let targets = Set(failures.keys).union(unavailable.keys)
        for task in tasks {
            for item in task.items {
                guard let identity = item.media else { continue }
                let target = Self.originalURL(identity, folder: folder)
                if retry && !targets.isEmpty && !targets.contains(target) { continue }
                if pending[target]?.contains(where: { $0.id == item.id }) != true {
                    if pending[target] == nil { order.append(target) }
                    pending[target, default: []].append(Source(id: item.id, identity: identity))
                }
            }
        }
        if let work { return work }
        completed = 0
        let operation = Task { @MainActor in
            defer { work = nil; active = nil; order.removeAll() }
            var firstFailure: Error?
            while completed < order.count {
                let target = order[completed]
                guard let candidates = pending[target] else { throw CancellationError() }
                try Task.checkCancellation()
                pending[target] = nil
                active = target
                defer { completed += 1; active = nil }
                failures[target] = nil
                unavailable[target] = nil
                let identity = candidates[0].identity
                do {
                    switch UbiquitousPath.presence(of: target) {
                    case .placeholder: continue
                    case .downloaded:
                        let actual = try await inspector.inspect(target).identity(audioTrackID: identity.audioTrackID)
                        guard identity.matchesContent(of: actual) else { throw MediaAccessError.fileChanged }
                        continue
                    case .missing: break
                    }
                    var sourceError: Error?
                    var sourceURL: URL?
                    for candidate in candidates {
                        do {
                            guard let source = try await mediaStore.resolve(mediaID: candidate.id, identity: candidate.identity) else { continue }
                            let access = source.url.startAccessingSecurityScopedResource()
                            defer { if access { source.url.stopAccessingSecurityScopedResource() } }
                            let actual = try await inspector.inspect(source.url).identity(audioTrackID: candidate.identity.audioTrackID)
                            guard candidate.identity.matchesContent(of: actual) else { throw MediaAccessError.fileChanged }
                            sourceURL = source.url
                            break
                        } catch is CancellationError { throw CancellationError() }
                        catch { sourceError = error }
                    }
                    guard let sourceURL else {
                        if let sourceError { throw sourceError }
                        unavailable[target] = identity.fileName
                        continue
                    }
                    let access = sourceURL.startAccessingSecurityScopedResource()
                    defer { if access { sourceURL.stopAccessingSecurityScopedResource() } }
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try await copyOriginal(sourceURL, identity: identity, to: target, presenter: presenter)
                    onCopied?(target)
                } catch is CancellationError { throw CancellationError() }
                catch {
                    failures[target] = identity.fileName + " — " + error.localizedDescription
                    if firstFailure == nil { firstFailure = error }
                }
            }
            try Task.checkCancellation()
            if let firstFailure { throw firstFailure }
        }
        work = operation
        return operation
    }

    /// Validation precedes publication; a changed source never acquires the expected hash filename.
    private func copyOriginal(_ sourceURL: URL, identity: MediaIdentity, to target: URL, presenter: SharedFolderPresenter?) async throws {
        let temporary = target.deletingLastPathComponent().appendingPathComponent("\(UUID()).partial")
            .appendingPathExtension(target.pathExtension)
        do {
            try await Self.coordinateOriginal(presenter) { coordinator in
                try coordinator.read(at: sourceURL) {
                    try Task.checkCancellation()
                    try FileManager.default.copyItem(at: $0, to: temporary)
                }
            }
            try Task.checkCancellation()
            let actual = try await inspector.inspect(temporary).identity(audioTrackID: identity.audioTrackID)
            guard identity.matchesContent(of: actual) else { throw MediaAccessError.fileChanged }
            try await Self.coordinateOriginal(presenter) { coordinator in
                try coordinator.write(at: target) {
                    try Task.checkCancellation()
                    try FileManager.default.moveItem(at: temporary, to: $0)
                }
            }
        } catch {
            let cause = error
            if FileManager.default.fileExists(atPath: temporary.path) {
                do { try FileManager.default.removeItem(at: temporary) }
                catch { throw TaskDeletionError.cleanupFailed(["\(temporary.path)：\(error.localizedDescription)"]) }
            }
            throw cause
        }
    }

    @concurrent private static func coordinateOriginal(_ presenter: SharedFolderPresenter?,
        _ operation: @Sendable (NSFileCoordinator) throws -> Void) async throws {
        try Task.checkCancellation()
        try operation(NSFileCoordinator(filePresenter: presenter))
    }

    nonisolated static func originalURL(_ identity: MediaIdentity, folder: URL) -> URL {
        let ext = (identity.fileName as NSString).pathExtension.lowercased()
        let base = folder.appendingPathComponent("Media", isDirectory: true).appendingPathComponent(identity.fingerprint)
        return ext.isEmpty ? base : base.appendingPathExtension(ext)
    }

}
