import Foundation
import Observation
import VoxlineCore

/// Shared editing state; platform views supply their current item and atomic commit operation.
@Observable @MainActor
final class ProofreadingSession {
    struct TranscriptRow: Identifiable {
        var id: UUID { cue.id }
        let cue: SubtitleCue
        let nextCue: SubtitleCue?
    }

    var previewKind: SRTOutputKind
    var searchQuery = ""
    private(set) var transcriptRows: [TranscriptRow] = []
    enum Filter { case all, pending, failed }
    var filter = Filter.all { didSet { filterTranscriptRows() } }
    private(set) var pendingCount = 0
    private(set) var failedCount = 0
    var hasUntranslatedCues: Bool { pendingCount + failedCount > 0 }
    var readingMode = false
    @ObservationIgnored private var allTranscriptRows: [TranscriptRow] = []
    var errorMessage: String?
    var editingSnapshot: SubtitleCue?
    var sourceDraft = ""
    var translationDraft = ""
    var isSelecting = false
    var selectedCueIDs = Set<UUID>()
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
        guard allTranscriptRows.count != cues.count ||
              !zip(allTranscriptRows, cues).allSatisfy({ $0.cue == $1 }) else { return }
        allTranscriptRows = cues.indices.map { index in
            TranscriptRow(cue: cues[index], nextCue: index + 1 < cues.count ? cues[index + 1] : nil)
        }
        pendingCount = cues.count { $0.translation == .pending }
        failedCount = cues.count { if case .failed = $0.translation { true } else { false } }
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
        if searchQuery.isEmpty && filter == .all { transcriptRows = allTranscriptRows; return }
        transcriptRows = allTranscriptRows.filter { row in
            switch (filter, row.cue.translation) {
            case (.all, _), (.pending, .pending), (.failed, .failed): break
            default: return false
            }
            if searchQuery.isEmpty { return true }
            if row.cue.sourceText.localizedCaseInsensitiveContains(searchQuery) { return true }
            if case .succeeded(let text, _) = row.cue.translation { return text.localizedCaseInsensitiveContains(searchQuery) }
            return false
        }
    }

    func adjacentCue(to id: UUID?, at milliseconds: Int64, forward: Bool) -> SubtitleCue? {
        if let index = transcriptRows.firstIndex(where: { $0.id == id }) {
            let next = index + (forward ? 1 : -1)
            return transcriptRows.indices.contains(next) ? transcriptRows[next].cue : nil
        }
        return forward ? transcriptRows.first { $0.cue.startMilliseconds >= milliseconds }?.cue
            : transcriptRows.last { $0.cue.startMilliseconds < milliseconds }?.cue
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
        if let next, let row = transcriptRows.first(where: { $0.id == next.id }) { beginEditing(row.cue) }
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
