import Foundation
import OSLog
import VoxlineCore

/// Owns local managed task journal state, snapshot digest caches, and background compaction scheduling.
@MainActor
final class TaskJournalStore {
    private struct State {
        let url: URL
        let journalURL: URL
        var baseDigest: String
        var lastSeq: UInt64
        var entryCount: Int
        var approxBytes: Int
        var pendingTrailingLines: [Data] = []
        var isCompacting = false
    }

    let tasksDirectory: URL
    private let compactionInterval: Duration
    var taskProvider: (@MainActor (UUID) -> (task: ProcessingTask, url: URL)?)?

    var onCompactionError: (@MainActor (any Error) -> Void)?
    private var states: [UUID: State] = [:]
    private var compactionTasks: [UUID: Task<Void, Never>] = [:]
    private var activeCompactions: [UUID: Task<Void, any Error>] = [:]
    private var snapshotDigests: [URL: String] = [:]

    private static let logger = Logger(subsystem: "dev.voxline.workflow", category: "TaskJournalStore")
    private static let maxJournalEntries = 256
    private static let maxJournalBytes = 4 * 1_048_576

    init(tasksDirectory: URL, compactionInterval: Duration) {
        self.tasksDirectory = tasksDirectory
        self.compactionInterval = compactionInterval
    }

    nonisolated static func journalURL(for taskURL: URL, tasksDirectory: URL) -> URL? {
        guard taskURL.deletingLastPathComponent().standardizedFileURL.path == tasksDirectory.standardizedFileURL.path,
              taskURL.pathExtension == "voxline" else { return nil }
        return tasksDirectory.appendingPathComponent(".journals", isDirectory: true)
            .appendingPathComponent(taskURL.deletingPathExtension().lastPathComponent)
            .appendingPathExtension("journal")
    }

    func journalURL(for taskURL: URL) -> URL? { Self.journalURL(for: taskURL, tasksDirectory: tasksDirectory) }

    func hasPendingChanges(_ id: UUID) -> Bool { states[id] != nil }

    func adoptRecovered(_ recovery: TaskJournal.RecoveryResult, at url: URL) {
        let id = recovery.task.id
        snapshotDigests[url.standardizedFileURL] = recovery.snapshotDigest
        guard recovery.hasPendingEntries, let journal = journalURL(for: url) else { return }
        states[id] = State(url: url, journalURL: journal, baseDigest: recovery.snapshotDigest,
                           lastSeq: recovery.lastSequence, entryCount: recovery.entryCount, approxBytes: recovery.approxBytes)
        scheduleCompaction(for: id, immediate: false)
    }

    func forgetArchivedSnapshots(_ urls: Set<URL>) {
        for key in snapshotDigests.keys where urls.contains(key.resolvingSymlinksInPath().standardizedFileURL) {
            snapshotDigests[key] = nil
        }
    }

    func invalidateIfURLChanged(taskID: UUID, url: URL) {
        guard let existing = states[taskID], existing.url.standardizedFileURL != url.standardizedFileURL else { return }
        cancelTimer(for: taskID)
        states[taskID] = nil
    }

    func prepareDelta(taskID: UUID, at url: URL) throws -> (journalURL: URL, baseDigest: String, nextSeq: UInt64)? {
        guard let journalURL = journalURL(for: url) else { return nil }
        try TaskJournal.verifyRegularFile(at: url)
        let key = url.standardizedFileURL
        let baseDigest: String
        if let existing = states[taskID], existing.url.standardizedFileURL == key {
            baseDigest = existing.baseDigest
        } else if let cached = snapshotDigests[key] {
            baseDigest = cached
        } else {
            let computed = TaskJournal.digest(of: try Data(contentsOf: url))
            snapshotDigests[key] = computed
            baseDigest = computed
        }
        return (journalURL, baseDigest, (states[taskID]?.lastSeq ?? 0) + 1)
    }

    func matchesPrepared(taskID: UUID, url: URL, baseDigest: String, nextSeq: UInt64) -> Bool {
        let key = url.standardizedFileURL
        if let state = states[taskID] {
            return state.url.standardizedFileURL == key && state.baseDigest == baseDigest && state.lastSeq + 1 == nextSeq
        }
        return nextSeq == 1 && snapshotDigests[key] == baseDigest
    }

    func appendDelta(_ line: Data, taskID: UUID, url: URL, journalURL: URL, baseDigest: String, seq: UInt64) throws {
        try TaskJournal.appendEncodedDelta(line, baseDigest: baseDigest, to: journalURL)
        if var state = states[taskID], state.url.standardizedFileURL == url.standardizedFileURL {
            state.lastSeq = seq
            state.entryCount += 1
            state.approxBytes += line.count
            if state.isCompacting { state.pendingTrailingLines.append(line) }
            states[taskID] = state
            if !state.isCompacting {
                scheduleCompaction(for: taskID, immediate: state.entryCount >= Self.maxJournalEntries || state.approxBytes >= Self.maxJournalBytes)
            }
        } else {
            states[taskID] = State(url: url, journalURL: journalURL, baseDigest: baseDigest,
                                   lastSeq: seq, entryCount: 1, approxBytes: line.count)
            scheduleCompaction(for: taskID, immediate: false)
        }
    }

    func commitFullSnapshot(_ data: Data, taskID: UUID, url: URL) throws {
        cancelTimer(for: taskID)
        let journal = journalURL(for: url)
        let digest = try TaskJournal.replaceSnapshot(data: data, targetURL: url, journalURL: journal,
                                                     lastSeq: matchingSeq(for: taskID, url: url),
                                                     expectedBase: snapshotDigests[url.standardizedFileURL])
        if journal != nil {
            snapshotDigests[url.standardizedFileURL] = digest
            states[taskID] = nil
        }
    }

    func commitStagedSnapshot(stagedURL: URL, digest: String, taskID: UUID, url: URL) throws {
        guard let journal = journalURL(for: url) else {
            try? FileManager.default.removeItem(at: stagedURL)
            throw CocoaError(.fileWriteUnknown)
        }
        cancelTimer(for: taskID)
        let lastSeq = matchingSeq(for: taskID, url: url)
        let compactedSeq = lastSeq ?? .max
        try TaskJournal.finalizeCompaction(stagedURL: stagedURL, targetDigest: digest,
            compactedSeq: compactedSeq, commitSeq: lastSeq.map { $0 + 1 } ?? 0, currentSeq: compactedSeq,
            targetURL: url, journalURL: journal, expectedBase: snapshotDigests[url.standardizedFileURL])
        snapshotDigests[url.standardizedFileURL] = digest
        states[taskID] = nil
    }

    func flush(taskID: UUID? = nil) async throws {
        let targets = taskID.map { [$0] } ?? Array(states.keys)
        var firstFailure: (any Error)?
        for id in targets {
            cancelTimer(for: id)
            do { try await compactTask(id, drain: true) }
            catch { if firstFailure == nil { firstFailure = error } }
        }
        if let firstFailure { throw firstFailure }
    }

    func flushSync(taskID: UUID? = nil) {
        for id in taskID.map({ [$0] }) ?? Array(states.keys) {
            guard let state = states[id], let current = taskProvider?(id),
                  current.url.standardizedFileURL == state.url.standardizedFileURL else { continue }
            do { try commitFullSnapshot(try TaskDocumentCodec.encode(current.task), taskID: id, url: state.url) }
            catch { Self.logger.error("Synchronous journal compaction failed: \(error.localizedDescription)") }
        }
    }

    func cancelAndClear(taskID: UUID, url: URL) async {
        cancelTimer(for: taskID)
        if let running = activeCompactions[taskID] { _ = try? await running.value }
        states[taskID] = nil
        snapshotDigests[url.standardizedFileURL] = nil
    }

    private func matchingSeq(for taskID: UUID, url: URL) -> UInt64? {
        states[taskID]?.url.standardizedFileURL == url.standardizedFileURL ? states[taskID]?.lastSeq : nil
    }

    private func cancelTimer(for taskID: UUID) {
        compactionTasks[taskID]?.cancel()
        compactionTasks[taskID] = nil
    }

    private func scheduleCompaction(for taskID: UUID, immediate: Bool) {
        if immediate { cancelTimer(for: taskID) }
        guard compactionTasks[taskID] == nil else { return }
        let delay: Duration = immediate ? .zero : compactionInterval
        compactionTasks[taskID] = Task { [weak self] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.compactionTasks[taskID] = nil
            do { try await self.compactTask(taskID, drain: false) }
            catch {
                Self.logger.error("Background journal compaction failed: \(error.localizedDescription)")
                self.onCompactionError?(error)
            }
        }
    }

    private func compactTask(_ taskID: UUID, drain: Bool) async throws {
        while let running = activeCompactions[taskID] { try await running.value }
        guard states[taskID] != nil else { return }
        cancelTimer(for: taskID)
        let work = Task { @MainActor in
            defer { activeCompactions[taskID] = nil }
            while var state = states[taskID], let current = taskProvider?(taskID),
                  current.url.standardizedFileURL == state.url.standardizedFileURL {
                let compactedSeq = state.lastSeq, expectedBase = state.baseDigest
                let targetURL = state.url, journalURL = state.journalURL
                state.isCompacting = true; state.pendingTrailingLines = []
                states[taskID] = state
                do {
                    let (stagedURL, targetDigest) = try await Task.detached(priority: .utility) {
                        try TaskJournal.stageSnapshot(current.task, alongside: targetURL)
                    }.value
                    guard let latestState = states[taskID], latestState.baseDigest == expectedBase,
                          latestState.url.standardizedFileURL == targetURL.standardizedFileURL else {
                        try? FileManager.default.removeItem(at: stagedURL)
                        return
                    }
                    let trailing = latestState.pendingTrailingLines
                    try TaskJournal.finalizeCompaction(stagedURL: stagedURL, targetDigest: targetDigest,
                        compactedSeq: compactedSeq, commitSeq: latestState.lastSeq + 1, currentSeq: latestState.lastSeq,
                        targetURL: targetURL, journalURL: journalURL, trailingLines: trailing, expectedBase: expectedBase)
                    snapshotDigests[targetURL.standardizedFileURL] = targetDigest
                    if latestState.lastSeq == compactedSeq {
                        states[taskID] = nil
                    } else {
                        let bytes = trailing.reduce(0) { $0 + $1.count }
                        states[taskID] = State(url: targetURL, journalURL: journalURL, baseDigest: targetDigest,
                            lastSeq: latestState.lastSeq, entryCount: trailing.count, approxBytes: bytes)
                        if !drain {
                            scheduleCompaction(for: taskID, immediate: trailing.count >= Self.maxJournalEntries || bytes >= Self.maxJournalBytes)
                            break
                        }
                    }
                } catch {
                    if var failed = states[taskID], failed.baseDigest == expectedBase {
                        failed.isCompacting = false; failed.pendingTrailingLines = []
                        states[taskID] = failed
                    }
                    throw error
                }
            }
        }
        activeCompactions[taskID] = work
        try await work.value
    }
}
