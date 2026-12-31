import Foundation
import Testing
import VoxlineCore
import VoxlineWorkflow
@testable import VoxlineApp

@Suite("Proofreading commits", .serialized) @MainActor
struct ProofreadingSessionTests {
    @Test func replacementHistoryIsAtomicAndBranchesOnlyAfterSaving() async throws {
        var cue = try SubtitleCue(id: UUID(), startMilliseconds: 1000, endMilliseconds: 2000, sourceText: "Kid kid")
        cue.translation = .succeeded(text: "kid", sourceRevision: 1)
        let original = TaskMediaItem(title: "Clip", kind: .audio, source: .unassociated, cues: [cue])
        let session = ProofreadingSession(item: original)
        let matches = try await SubtitleReplacement.matches(in: [cue], query: "Kid", replacement: "Kit", kind: .bilingual, caseSensitive: false)
        let match = try #require(matches.first)
        #expect(match.count == 3 && match.updated.sourceText == "Kit Kit")
        #expect(match.updated.translation == .succeeded(text: "Kit", sourceRevision: 2))
        let source = try await SubtitleReplacement.matches(in: [cue], query: "Kid", replacement: "Kit", kind: .source, caseSensitive: true)
        #expect(source.first?.updated.translation == cue.translation && source.first?.updated.sourceText == "Kit kid")
        var saved = original
        saved.cues = [match.updated]
        session.recordSavedChange(saved, comparedTo: original)
        var next = saved
        next.cues = []
        session.recordSavedChange(next, comparedTo: saved)
        try session.undo(in: next) { updated, _ in #expect(updated == saved) }
        try session.undo(in: saved) { updated, _ in #expect(updated == original) }
        #expect(throws: CheckpointError.self) { try session.redo(in: original) { _, _ in throw CheckpointError.editedCue } }
        try session.redo(in: original) { updated, _ in #expect(updated == saved) }
        #expect(session.canRedo(in: saved))
        session.recordSavedChange(original, comparedTo: saved)
        #expect(!session.canRedo(in: original))
    }

    @Test func selectionExcludesNestedOverlapsFromExportAndReplacement() async throws {
        let long = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 5000, sourceText: "Repeat")
        let short = try SubtitleCue(id: UUID(), startMilliseconds: 2000, endMilliseconds: 3000, sourceText: "Repeat")
        let item = TaskMediaItem(title: "Clip", kind: .audio, source: .unassociated, cues: [long, short])
        let session = ProofreadingSession(item: item)
        session.selectedCueIDs = [long.id]
        #expect(session.selectionIsContinuous && session.selectedItem(from: item).cues == [long])
        let matches = try await SubtitleReplacement.matches(in: item.cues, selection: session.selectedCueIDs,
            query: "Repeat", replacement: "Edited", kind: .source, caseSensitive: true)
        #expect(matches.map(\.original) == [long])
        var revised = item
        try revised.replaceSelection(session.selectedCues, with: matches.map(\.updated))
        #expect(revised.cues.last == short)
        #expect(throws: CheckpointError.editedCue) { try revised.replaceSelection([long], with: []) }
    }

    @Test func reviewAndCalibrationIncludeUntranslatedLines() throws {
        let first = try SubtitleCue(id: UUID(), startMilliseconds: 1000, endMilliseconds: 2000, sourceText: "Repeat this")
        let second = try SubtitleCue(id: UUID(), startMilliseconds: 1900, endMilliseconds: 2200, sourceText: first.sourceText)
        let item = TaskMediaItem(title: "Clip", kind: .audio, source: .unassociated, cues: [first, second])
        let session = ProofreadingSession(item: item)
        session.filter = .issue(.timing)
        #expect(session.visibleCues == [second] && session.polishableCues.isEmpty)
        session.filter = .issue(.repetition)
        #expect(session.visibleCues == [second])
        session.ignoreIssues(for: second)
        #expect(session.visibleCues.isEmpty)
        let mapped = try SubtitleTimeOffset.calibrated(item.cues, source: 1000...2000, target: 1200...2400, withinDuration: 3000)
        #expect(mapped[0].id == first.id && mapped[1].endMilliseconds == 2640)
        #expect(throws: DomainValidationError.self) {
            try SubtitleTimeOffset.calibrated(item.cues, source: 1000...2000, target: 1200...2400, withinDuration: 2500)
        }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        session.setVisible(second.id, true)
        session.rememberPosition(mediaID: item.id, seconds: 1.9, defaults: defaults)
        let reopened = ProofreadingSession(previewKind: .source)
        #expect(reopened.takeSavedCue(mediaID: item.id, defaults: defaults) == nil)
        reopened.updateMedia(item)
        #expect(reopened.takeSavedCue(mediaID: item.id, defaults: defaults) == second.id)
        #expect(reopened.takeSavedCue(mediaID: item.id, defaults: defaults) == nil)
        #expect(ProofreadingSession(item: item).takeSavedCue(mediaID: UUID(), defaults: defaults) == nil)
    }

    @Test func advanceUsesFilteredOrderButMergeKeepsPhysicalNeighbor() async throws {
        var cues = try (0..<4).map { index -> SubtitleCue in
            let start = Int64(index * 1000)
            return try SubtitleCue(id: UUID(), startMilliseconds: start, endMilliseconds: start + 500,
                            sourceText: index == 3 ? "Other" : "Match \(index)")
        }
        cues[1].translation = .failed(reason: "offline")
        let item = TaskMediaItem(title: "Test", kind: .audio, source: .unassociated, cues: cues)
        let session = ProofreadingSession(item: item)
        session.filter = .failed
        #expect(session.visibleCues == [cues[1]])
        session.searchQuery = "match"
        await session.refreshSearchResults()
        session.filter = .pending
        #expect(session.pendingCount == 3 && session.failedCount == 1)
        #expect(session.visibleCues == [cues[0], cues[2]])
        #expect(session.visibleCues.first.flatMap { session.nextCue(after: $0) } == cues[1])
        #expect(session.adjacentCue(to: nil, at: 1700, forward: false) == cues[0])
        session.beginEditing(cues[0])
        session.translationDraft = "Done"
        #expect(throws: CheckpointError.self) {
            try session.saveEditing(in: item, advance: true) { _, _ in throw CheckpointError.editedCue }
        }
        #expect(session.editingSnapshot == cues[0] && session.translationDraft == "Done")
        var saved = item
        try session.saveEditing(in: item, advance: true) { saved = $0; #expect($1 == item) }
        #expect(session.editingSnapshot == cues[2] && session.translationDraft.isEmpty)
        #expect(session.pendingCount == 2 && saved.cues[0].hasTranslation)
        try session.saveEditing(in: saved, advance: true) { _, _ in }
        #expect(session.editingSnapshot == nil)
    }

    @Test func failedSaveRetainsDraftAndRetryUsesTheSameEditingSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cue = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 1000, sourceText: "Before")
        let item = TaskMediaItem(title: "Media", kind: .audio, source: .unassociated, cues: [cue])
        let task = ProcessingTask(title: "Proofreading", items: [item])
        let library = TaskLibrary(tasksDirectory: root)
        try library.save(task)
        let session = ProofreadingSession(previewKind: .source)
        session.updateSubtitles(item.cues)
        #expect(session.hasUntranslatedCues)
        session.searchQuery = "人工译文"
        await session.refreshSearchResults()
        #expect(session.visibleCues.isEmpty)
        session.beginEditing(cue)
        session.sourceDraft = "Corrected"
        session.translationDraft = "人工译文"
        let file = library.defaultURL(for: task.id)
        let backup = root.appendingPathComponent("task.backup")
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) {
            try session.saveEditing(in: item) { edited, original in
                try library.updateItem(edited, taskID: task.id, comparedTo: original)
            }
        }
        #expect(library.task(for: task.id) == task)
        #expect(session.editingSnapshot == cue)
        #expect(session.sourceDraft == "Corrected" && session.translationDraft == "人工译文")
        #expect(!session.canUndo(in: item))
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)
        try session.saveEditing(in: item) { edited, original in
            try library.updateItem(edited, taskID: task.id, comparedTo: original)
        }
        let saved = try #require(TaskLibrary(tasksDirectory: root).task(for: task.id)?.items.first)
        #expect(saved.cues.first?.sourceText == "Corrected")
        #expect(saved.cues.first?.hasTranslation == true)
        #expect(session.editingSnapshot == nil)
        #expect(session.canUndo(in: saved))
        #expect(session.visibleCues.first == saved.cues.first)
        #expect(session.visibleCues.first.flatMap { session.nextCue(after: $0) } == nil)
        #expect(!session.hasUntranslatedCues)
        session.updateSubtitles(saved.cues) // The page receives the same successful save via observation.
        session.searchQuery = "Corrected"
        await session.refreshSearchResults()
        #expect(session.visibleCues.first == saved.cues.first)
        session.beginEditing(try #require(saved.cues.first))
        session.sourceDraft = "Unsaved draft"
        #expect(!session.canUndo(in: saved))
        #expect(throws: CheckpointError.editedCue) {
            try session.undo(in: saved) { _, _ in Issue.record("Subtitle undo interrupted text editing") }
        }
        #expect(session.sourceDraft == "Unsaved draft")
        #expect(TaskLibrary(tasksDirectory: root).task(for: task.id)?.items.first == saved)
        session.cancelEditing()
        #expect(session.canUndo(in: saved))
        try session.undo(in: saved) { edited, original in
            try library.updateItem(edited, taskID: task.id, comparedTo: original)
        }
        #expect(session.hasUntranslatedCues)
        #expect(TaskLibrary(tasksDirectory: root).task(for: task.id)?.items.first == item)
    }

    @Test func undoPersistsThePreviousTimelineAndRejectsInterveningEdits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cues = try (0..<2).map { try SubtitleCue(id: UUID(), startMilliseconds: Int64($0 * 1000),
            endMilliseconds: Int64($0 * 1000 + 500), sourceText: "Line \($0)") }
        let original = TaskMediaItem(title: "Media", kind: .audio, source: .unassociated, cues: cues)
        let task = ProcessingTask(title: "Proofreading", items: [original])
        let library = TaskLibrary(tasksDirectory: root)
        try library.save(task)
        let session = ProofreadingSession(item: original)
        session.searchQuery = "Line 0"
        await session.refreshSearchResults()
        #expect(session.visibleCues.count == 1)
        #expect(session.visibleCues.first.flatMap { session.nextCue(after: $0) } == cues[1])
        var deleted = original
        try deleted.deleteSubtitles(comparedTo: [cues[0]])
        try session.saveChanges(deleted, comparedTo: original) { edited, before in
            try library.updateItem(edited, taskID: task.id, comparedTo: before)
        }
        var newer = deleted
        try newer.editSubtitle(comparedTo: cues[1], sourceText: "New manual edit", translationText: "")
        try library.updateItem(newer, taskID: task.id, comparedTo: deleted)
        #expect(!session.canUndo(in: newer))
        #expect(session.visibleCues.isEmpty)
        #expect(throws: CheckpointError.editedCue) { try session.undo(in: newer) { _, _ in Issue.record("Stale undo reached persistence") } }
        #expect(library.task(for: task.id)?.items[0] == newer)
        // A separately saved operation can be undone against its exact accepted timeline.
        var merged = newer
        try merged.insertSubtitle(cues[0])
        try session.saveChanges(merged, comparedTo: newer) { edited, before in
            try library.updateItem(edited, taskID: task.id, comparedTo: before)
        }
        try session.undo(in: merged) { edited, before in
            try library.updateItem(edited, taskID: task.id, comparedTo: before)
        }
        #expect(TaskLibrary(tasksDirectory: root).task(for: task.id)?.items[0] == newer)
        #expect(!session.canUndo(in: newer))
    }

    @Test func deletingTheLastSubtitleCanBeSavedAndUndone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var cue = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 1000, sourceText: "Manual source")
        cue.translation = .succeeded(text: "人工译文", sourceRevision: cue.sourceRevision)
        let original = TaskMediaItem(title: "Media", kind: .audio, source: .unassociated, cues: [cue])
        let task = ProcessingTask(title: "Last subtitle", items: [original])
        let library = TaskLibrary(tasksDirectory: root)
        try library.save(task)
        let session = ProofreadingSession(item: original)
        var deleted = original
        try deleted.deleteSubtitles(comparedTo: [cue])
        try session.saveChanges(deleted, comparedTo: original) { edited, before in
            try library.updateItem(edited, taskID: task.id, comparedTo: before)
        }
        #expect(TaskLibrary(tasksDirectory: root).task(for: task.id)?.items.first?.cues.isEmpty == true)
        #expect(session.canUndo(in: deleted))
        try session.undo(in: deleted) { edited, before in
            try library.updateItem(edited, taskID: task.id, comparedTo: before)
        }
        #expect(TaskLibrary(tasksDirectory: root).task(for: task.id)?.items.first == original)
    }

    @Test func sourceReplacementAndRecognitionResetUndoRestoreCheckpointTranslationsAndOrigin() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = try MediaIdentity(fileName: "clip.mp4", byteCount: 123,
            fingerprint: String(repeating: "a", count: 64), durationMilliseconds: 1000, audioTrackID: 1)
        let item = TaskMediaItem(title: "clip", kind: .video, source: .associated(media))
        let task = ProcessingTask(items: [item])
        let library = TaskLibrary(tasksDirectory: root)
        try library.save(task)
        let imported = try library.importOriginalSubtitles(.init(entries: [
            .init(startMilliseconds: 0, endMilliseconds: 800, text: "Original")
        ], origin: .file(name: "source.srt")), taskID: task.id, comparedTo: item)
        let session = ProofreadingSession(item: imported)
        session.beginEditing(imported.cues[0])
        session.sourceDraft = "Manual source"
        session.translationDraft = "人工译文"
        try session.saveEditing(in: imported) { updated, original in
            try library.updateItem(updated, taskID: task.id, comparedTo: original)
        }
        let edited = try #require(library.task(for: task.id)?.items.first)
        let reset = try library.useSpeechRecognition(taskID: task.id, comparedTo: edited)
        session.recordSavedChange(reset, comparedTo: edited)
        #expect(reset.checkpoint == nil && reset.cues.isEmpty && reset.importedSubtitleOrigin == nil)
        try session.undo(in: reset) { updated, original in
            try library.updateItem(updated, taskID: task.id, comparedTo: original)
        }
        #expect(TaskLibrary(tasksDirectory: root).task(for: task.id)?.items.first == edited)
        let replacement = try library.importOriginalSubtitles(.init(entries: [
            .init(startMilliseconds: 100, endMilliseconds: 500, text: "Replacement")
        ], origin: .file(name: "replacement.vtt")), taskID: task.id, comparedTo: edited, replacingExisting: true)
        session.recordSavedChange(replacement, comparedTo: edited)
        // A task updated after the preview was opened cannot be replaced by a stale import.
        #expect(throws: CheckpointError.editedCue) {
            try library.useSpeechRecognition(taskID: task.id, comparedTo: edited)
        }
        try session.undo(in: replacement) { updated, original in
            try library.updateItem(updated, taskID: task.id, comparedTo: original)
        }
        #expect(TaskLibrary(tasksDirectory: root).task(for: task.id)?.items.first == edited)
    }

    @Test func flaggedFilterTracksQualityIssuesAcrossBriefUpdatesAndManualFixes() throws {
        var first = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 2000, sourceText: "Use Voxline today.")
        first.translation = .succeeded(text: "今天使用声线。", sourceRevision: 1)
        var second = try SubtitleCue(id: UUID(), startMilliseconds: 2000, endMilliseconds: 4000, sourceText: "All good.")
        second.translation = .succeeded(text: "一切正常。", sourceRevision: 1)
        let brief = TranslationBrief(synopsis: "App demo", glossary: [.init(source: "Voxline", target: "Voxline")])
        var item = TaskMediaItem(title: "Demo", kind: .audio, source: .unassociated, cues: [first, second])
        let session = ProofreadingSession(item: item)
        session.filter = .flagged
        #expect(session.flaggedCount == 0 && session.visibleCues.isEmpty)

        item.translationBrief = brief
        session.updateSubtitles(item.cues, brief: item.translationBrief)
        session.isSelecting = true
        session.toggleVisibleSelection()
        #expect(session.selectedCueIDs == [first.id])
        #expect(session.selectedCues == [first])
        session.endSelection()
        #expect(session.flaggedCount == 1)
        #expect(session.visibleCues == [first])

        session.beginEditing(first)
        session.translationDraft = "今天使用 Voxline。"
        try session.saveEditing(in: item) { updated, _ in item = updated }
        #expect(session.flaggedCount == 0)
        #expect(session.visibleCues.isEmpty)
    }
}
