import Foundation
import Observation
import VoxlineCore
import VoxlineWorkflow

/// Shared editing state; platform views supply their current item and atomic commit operation.
@Observable @MainActor
final class ProofreadingSession {
    var previewKind: SRTOutputKind
    var searchQuery = ""
    private(set) var visibleCues: [SubtitleCue] = []
    enum Filter { case all, pending, failed }
    var filter = Filter.all { didSet { filterTranscriptRows() } }
    private(set) var pendingCount = 0
    private(set) var failedCount = 0
    var hasUntranslatedCues: Bool { pendingCount + failedCount > 0 }
    var readingMode = false
    private var allCues: [SubtitleCue] = []
    @ObservationIgnored private var positions: [UUID: Int] = [:]
    var errorMessage: String?
    var editingSnapshot: SubtitleCue?
    var sourceDraft = ""
    var translationDraft = ""
    var isSelecting = false
    var selectedCueIDs = Set<UUID>()
    var sheet: ProofreadingSheet?
    var confirmingSpeechRecognition = false
    var retranslatingCues: [SubtitleCue]?
    private var lastEdit: (before: TaskMediaItem, after: TaskMediaItem)?

    init(previewKind: SRTOutputKind) {
        self.previewKind = previewKind
    }

    convenience init(item: TaskMediaItem?) {
        self.init(previewKind: item?.cues.contains(where: \.hasTranslation) == true ? .bilingual : .source)
        updateSubtitles(item?.cues ?? [])
    }

    func updateSubtitles(_ cues: [SubtitleCue]) {
        guard allCues != cues else { return }
        allCues = cues
        var pending = 0, failed = 0
        positions.removeAll(keepingCapacity: true)
        positions.reserveCapacity(cues.count)
        for (index, cue) in cues.enumerated() {
            positions[cue.id] = index
            switch cue.translation {
            case .pending: pending += 1
            case .failed: failed += 1
            case .succeeded: break
            }
        }
        pendingCount = pending
        failedCount = failed
        filterTranscriptRows()
    }

    /// Called by the page's search task; a new query or leaving the page cancels the delay.
    func refreshSearchResults() async {
        if !searchQuery.isEmpty {
            do { try await Task.sleep(for: .milliseconds(200)) }
            // Sleep cancellation keeps the current results and never opens an editing alert.
            catch { return }
        }
        guard !Task.isCancelled else { return }
        filterTranscriptRows()
    }

    private func filterTranscriptRows() {
        if searchQuery.isEmpty && filter == .all { visibleCues = allCues; return }
        visibleCues = allCues.filter { cue in
            switch (filter, cue.translation) {
            case (.all, _), (.pending, .pending), (.failed, .failed): break
            default: return false
            }
            if searchQuery.isEmpty { return true }
            if cue.sourceText.localizedCaseInsensitiveContains(searchQuery) { return true }
            if case .succeeded(let text, _) = cue.translation { return text.localizedCaseInsensitiveContains(searchQuery) }
            return false
        }
    }

    // Merge always uses the physical neighbor, even when a filter hides it.
    func nextCue(after cue: SubtitleCue) -> SubtitleCue? {
        guard let index = positions[cue.id], index + 1 < allCues.count else { return nil }
        return allCues[index + 1]
    }

    func adjacentCue(to id: UUID?, at milliseconds: Int64, forward: Bool) -> SubtitleCue? {
        if let id, let index = visibleCues.count == allCues.count ? positions[id] : visibleCues.firstIndex(where: { $0.id == id }) {
            let next = index + (forward ? 1 : -1)
            return visibleCues.indices.contains(next) ? visibleCues[next] : nil
        }
        var lower = 0, upper = visibleCues.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if visibleCues[middle].startMilliseconds < milliseconds { lower = middle + 1 }
            else { upper = middle }
        }
        let index = forward ? lower : lower - 1
        return visibleCues.indices.contains(index) ? visibleCues[index] : nil
    }

    func endSelection() {
        isSelecting = false
        selectedCueIDs.removeAll()
    }

    func retranslate(_ cues: [SubtitleCue], taskID: UUID, mediaID: UUID, queue: TaskProcessingQueue) {
        do {
            try queue.startRetranslation(taskID: taskID, mediaID: mediaID, cueIDs: cues.map(\.id))
            endSelection()
        } catch { errorMessage = error.localizedDescription }
    }

    func delete(_ cues: [SubtitleCue], in item: TaskMediaItem, onCommit: (TaskMediaItem, TaskMediaItem) throws -> Void) {
        guard !cues.isEmpty else { return }
        do {
            var updated = item
            try updated.deleteSubtitles(comparedTo: cues)
            try saveChanges(updated, comparedTo: item, onCommit: onCommit)
            endSelection()
        } catch { errorMessage = error.localizedDescription }
    }

    func beginEditing(_ cue: SubtitleCue) {
        editingSnapshot = cue
        sourceDraft = cue.sourceText
        if case .succeeded(let text, _) = cue.translation { translationDraft = text }
        else { translationDraft = "" }
    }

    func cancelEditing() { editingSnapshot = nil }

    func saveEditing(in item: TaskMediaItem, advance: Bool = false, onCommit: (TaskMediaItem, TaskMediaItem) throws -> Void) throws {
        guard let snapshot = editingSnapshot else { throw CheckpointError.editedCue }
        let next = advance ? adjacentCue(to: snapshot.id, at: snapshot.endMilliseconds, forward: true) : nil
        var updated = item
        try updated.editSubtitle(comparedTo: snapshot, sourceText: sourceDraft, translationText: translationDraft)
        try saveChanges(updated, comparedTo: item, onCommit: onCommit)
        editingSnapshot = nil
        if let next, let cue = visibleCues.first(where: { $0.id == next.id }) { beginEditing(cue) }
    }

    func saveChanges(_ updated: TaskMediaItem, comparedTo original: TaskMediaItem,
                     onCommit: (TaskMediaItem, TaskMediaItem) throws -> Void) throws {
        try onCommit(updated, original)
        recordSavedChange(updated, comparedTo: original)
    }

    /// Also records commands whose checkpoint/source mutation was saved by the task library.
    func recordSavedChange(_ updated: TaskMediaItem, comparedTo original: TaskMediaItem) {
        if updated != original { lastEdit = (original, updated) }
        updateSubtitles(updated.cues)
        if !selectedCueIDs.isEmpty { selectedCueIDs.formIntersection(updated.cues.map(\.id)) }
        errorMessage = nil
    }

    func canUndo(in item: TaskMediaItem) -> Bool {
        editingSnapshot == nil && lastEdit?.after == item
    }

    func undo(in item: TaskMediaItem, onCommit: (TaskMediaItem, TaskMediaItem) throws -> Void) throws {
        guard editingSnapshot == nil, let edit = lastEdit, edit.after == item else { throw CheckpointError.editedCue }
        try onCommit(edit.before, item)
        updateSubtitles(edit.before.cues)
        lastEdit = nil
        if !selectedCueIDs.isEmpty { selectedCueIDs.formIntersection(edit.before.cues.map(\.id)) }
        errorMessage = nil
    }
}
