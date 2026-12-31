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
    enum Filter: Hashable { case all, pending, failed, flagged, issue(ProofreadingIssue.Category) }
    var filter = Filter.all { didSet { filterTranscriptRows() } }
    private(set) var pendingCount = 0
    private(set) var failedCount = 0
    private(set) var qualityIssues: [UUID: [ProofreadingIssue]] = [:]
    var flaggedCount: Int { qualityIssues.count }
    var polishableCues: [SubtitleCue] {
        allCues.filter { cue in qualityIssues[cue.id]?.contains { if case .translation = $0 { true } else { false } } == true }
    }

    func ignoreIssues(for cue: SubtitleCue) {
        qualityIssues.removeValue(forKey: cue.id)
        filterTranscriptRows()
    }
    var hasUntranslatedCues: Bool { pendingCount + failedCount > 0 }
    var readingMode = false
    private var allCues: [SubtitleCue] = []
    @ObservationIgnored private var inspector = SubtitleQualityInspector(glossary: [])
    private var targetLanguage: String?
    private var currentBrief: TranslationBrief?
    @ObservationIgnored private var positions: [UUID: Int] = [:]
    var errorMessage: String?
    var editingSnapshot: SubtitleCue?
    var sourceDraft = ""
    var translationDraft = ""
    var isSelecting = false
    var selectedCueIDs = Set<UUID>()
    var sheet: ProofreadingSheet?
    var confirmingSpeechRecognition = false
    var retranscribingItem: TaskMediaItem?
    var retranslatingCues: [SubtitleCue]?
    var polishingCues: [SubtitleCue]?
    @ObservationIgnored private var revisionInProgress = false
    private(set) var history: [TaskMediaItem] = []
    private(set) var cursor = 0
    @ObservationIgnored private var visibleIDs = Set<UUID>()
    @ObservationIgnored private var lastVisibleID: UUID?

    func setVisible(_ id: UUID, _ visible: Bool) {
        if visible { visibleIDs.insert(id) }
        else if visibleIDs.remove(id) != nil && visibleIDs.isEmpty { lastVisibleID = id }
    }

    func rememberPosition(mediaID: UUID, seconds: Double?, defaults: UserDefaults = .standard) {
        let key = "proofreading.\(mediaID)"
        if let seconds, seconds.isFinite { defaults.set(seconds, forKey: key + ".seconds") }
        let rows = visibleIDs.compactMap { positions[$0] }.sorted()
        if let id = editingSnapshot?.id ?? (rows.isEmpty ? lastVisibleID : allCues[rows[rows.count / 2]].id) {
            defaults.set(id.uuidString, forKey: key + ".cue")
        }
    }

    @ObservationIgnored private var restored = false

    func takeSavedCue(mediaID: UUID, defaults: UserDefaults = .standard) -> UUID? {
        guard !restored, !visibleCues.isEmpty else { return nil }
        restored = true
        guard let value = defaults.string(forKey: "proofreading.\(mediaID).cue"), let id = UUID(uuidString: value),
              positions[id] != nil else { return nil }
        return id
    }

    init(previewKind: SRTOutputKind) {
        self.previewKind = previewKind
    }

    convenience init(item: TaskMediaItem?) {
        self.init(previewKind: item?.cues.contains(where: \.hasTranslation) == true ? .bilingual : .source)
        targetLanguage = item?.checkpoint?.parameters.translation?.targetLanguage
        updateSubtitles(item?.cues ?? [], brief: item?.effectiveBrief)
    }

    func updateMedia(_ item: TaskMediaItem) {
        let language = item.checkpoint?.parameters.translation?.targetLanguage
        let changed = targetLanguage != language
        targetLanguage = language
        updateSubtitles(item.cues, brief: item.effectiveBrief, languageChanged: changed)
    }

    func updateSubtitles(_ cues: [SubtitleCue], brief: TranslationBrief? = nil, languageChanged: Bool = false) {
        guard languageChanged || allCues != cues || currentBrief != brief else { return }
        let glossaryChanged = languageChanged || allCues.isEmpty || currentBrief?.glossary != brief?.glossary
        if glossaryChanged { inspector = SubtitleQualityInspector(glossary: brief?.glossary ?? [], targetLanguage: targetLanguage) }
        var flagged: [UUID: [ProofreadingIssue]] = [:]
        var pending = 0, failed = 0
        positions.removeAll(keepingCapacity: true)
        positions.reserveCapacity(cues.count)
        for (index, cue) in cues.enumerated() {
            if !glossaryChanged, allCues.indices.contains(index), allCues[index] == cue,
               index == 0 || allCues[index - 1] == cues[index - 1] {
                flagged[cue.id] = qualityIssues[cue.id]
            } else {
                let issues = inspector.review(cue, previous: index > 0 ? cues[index - 1] : nil)
                if !issues.isEmpty { flagged[cue.id] = issues }
            }
            positions[cue.id] = index
            switch cue.translation {
            case .pending: pending += 1
            case .failed: failed += 1
            case .succeeded: break
            }
        }
        pendingCount = pending
        failedCount = failed
        allCues = cues
        currentBrief = brief
        qualityIssues = flagged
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
        defer { if isSelecting { selectedCueIDs.formIntersection(visibleCues.map(\.id)) } }
        if searchQuery.isEmpty && filter == .all { visibleCues = allCues; return }
        visibleCues = allCues.filter { cue in
            switch filter {
            case .all: break
            case .pending: guard case .pending = cue.translation else { return false }
            case .failed: guard case .failed = cue.translation else { return false }
            case .issue(let category): guard qualityIssues[cue.id]?.contains(where: { $0.category == category }) == true else { return false }
            case .flagged: guard qualityIssues[cue.id] != nil else { return false }
            }
            if searchQuery.isEmpty { return true }
            if cue.sourceText.localizedCaseInsensitiveContains(searchQuery) { return true }
            if case .succeeded(let text, _) = cue.translation { return text.localizedCaseInsensitiveContains(searchQuery) }
            return false
        }
    }

    func speakerLabel(for cue: SubtitleCue) -> String? {
        guard let speaker = cue.speaker else { return nil }
        if filter == .all, searchQuery.isEmpty, let i = positions[cue.id], i > 0, allCues[i - 1].speaker == speaker { return nil }
        return String(speaker.split(separator: ":", maxSplits: 1).last ?? "")
    }

    var selectedCues: [SubtitleCue] { visibleCues.filter { selectedCueIDs.contains($0.id) } }

    func selectedItem(from item: TaskMediaItem) -> TaskMediaItem {
        var copy = item
        copy.cues = selectedCues
        return copy
    }

    var selectionIsContinuous: Bool {
        let indices = selectedCueIDs.compactMap { positions[$0] }
        guard let first = indices.min(), let last = indices.max() else { return false }
        return last - first + 1 == selectedCueIDs.count
    }

    func toggleVisibleSelection() {
        selectedCueIDs = selectedCueIDs.count == visibleCues.count ? [] : Set(visibleCues.map(\.id))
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

    @discardableResult
    func retranslate(_ cues: [SubtitleCue], taskID: UUID, mediaID: UUID, queue: TaskProcessingQueue, mode: TranslationMode = .translate) -> Task<Void, Never> {
        Task { [self] in
            do {
                try await queue.startRetranslation(taskID: taskID, mediaID: mediaID, cueIDs: cues.map(\.id), mode: mode) { [weak self] before, after in
                    guard let self, self.revisionInProgress else { return }
                    self.recordSavedChange(after, comparedTo: before)
                }
                revisionInProgress = true
                endSelection()
            } catch { errorMessage = error.localizedDescription }
        }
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
        revisionInProgress = false
        if updated != original {
            if history.isEmpty || history[cursor] != original { history = [original]; cursor = 0 }
            history.removeSubrange((cursor + 1)...)
            history.append(updated)
            if history.count > 21 { history.removeFirst() }
            cursor = history.count - 1
        }
        updateMedia(updated)
        if !selectedCueIDs.isEmpty { selectedCueIDs.formIntersection(updated.cues.map(\.id)) }
        errorMessage = nil
    }

    func canUndo(in item: TaskMediaItem) -> Bool {
        editingSnapshot == nil && cursor > 0 && history[cursor] == item
    }

    func undo(in item: TaskMediaItem, onCommit: (TaskMediaItem, TaskMediaItem) throws -> Void) throws {
        try restore(cursor - 1, in: item, onCommit: onCommit)
    }

    func canRedo(in item: TaskMediaItem) -> Bool {
        editingSnapshot == nil && cursor + 1 < history.count && history[cursor] == item
    }

    func redo(in item: TaskMediaItem, onCommit: (TaskMediaItem, TaskMediaItem) throws -> Void) throws {
        try restore(cursor + 1, in: item, onCommit: onCommit)
    }

    func restore(_ index: Int, in item: TaskMediaItem, onCommit: (TaskMediaItem, TaskMediaItem) throws -> Void) throws {
        guard editingSnapshot == nil, history.indices.contains(index), history[cursor] == item else { throw CheckpointError.editedCue }
        let target = history[index]
        try onCommit(target, item)
        cursor = index
        updateMedia(target)
        selectedCueIDs.formIntersection(target.cues.map(\.id))
        errorMessage = nil
    }
}
