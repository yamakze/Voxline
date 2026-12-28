import Foundation
import VoxlineCore
import VoxlineTranslation

extension TaskProcessingQueue {
    @concurrent static func translationPlan(for snapshot: TaskMediaItem, settings: TranslationSettings,
                                             limit: Int = .max, selection: [UUID]? = nil,
                                             mode: TranslationMode = .translate) async throws -> (TaskMediaItem, [UUID]) {
        var item = snapshot
        // Settled cues can be paired with a different file for playback.
        guard let record = item.checkpoint, let media = item.media,
              record.transcriptionSettled || record.media.matchesContent(of: media) else {
            throw CheckpointError.incompatibleContext
        }
        let cues = item.cues
        let brief = item.effectiveBrief
        var reusable: [UUID] = []
        let added = try item.prepareTranslationBatches(mode: mode) { plan in
            if let selection {
                guard plan.translationBatchIDs.isEmpty else {
                    throw QueueError.unavailable(String(localized: "存在未完成的翻译批次，请先在队列中继续或重试。", bundle: voxlineLocalizationBundle))
                }
                guard !selection.isEmpty else { throw QueueError.noWork }
                return try SubtitleTranslationBatchPlanner.batches(cues: cues, pendingIDs: selection,
                    targetLanguage: settings.targetLanguage, batchSize: settings.batchSize, brief: brief, mode: mode)
            }
            if record.transcriptionSettled { reusable = plan.translationBatchIDs }
            let remainingSlots = limit == .max ? .max : max(0, limit - reusable.count)
            if remainingSlots == 0 { return [] }
            let count = plan.untranslatedCueIDs.count
            let size = settings.batchSize
            let eligible = record.transcriptionSettled ? count : count - count % size
            // Skip writing an unchanged partial checkpoint while waiting for more cues.
            if eligible == 0 && !record.transcriptionSettled { throw QueueError.noWork }
            let requested = eligible / size >= remainingSlots ? remainingSlots * size : eligible
            let batches = try SubtitleTranslationBatchPlanner.batches(cues: cues,
                pendingIDs: Array(plan.untranslatedCueIDs.prefix(requested)), targetLanguage: settings.targetLanguage,
                batchSize: size, brief: brief)
            return Array(batches.prefix(remainingSlots))
        }
        let ids = reusable + added
        if ids.isEmpty { try item.settleProcessingStatus() }
        return (item, ids)
    }

    nonisolated static func translationRequest(_ id: UUID, in item: TaskMediaItem, using index: TranslationCheckpointIndex,
                                               inspector: SubtitleQualityInspector? = nil) throws -> SubtitleTranslationRequest {
        guard let batches = item.checkpoint?.translationBatches, let position = index.batchPosition(id, in: batches) else {
            throw CheckpointError.unknownWork
        }
        let batch = batches[position]
        return try SubtitleTranslationRequest(inputs: batch.inputs, cues: item.cues,
            brief: item.effectiveBrief, mode: batch.mode, targetLanguage: item.checkpoint?.parameters.translation?.targetLanguage,
            inspector: inspector, cuePosition: { index.cuePosition($0, in: item.cues) })
    }
}
