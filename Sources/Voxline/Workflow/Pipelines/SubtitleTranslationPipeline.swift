import VoxlineCore
import VoxlineTranslation

public protocol SubtitleTranslationPipeline: Sendable {
    var supportsConcurrentRequests: Bool { get }
    func translate(settings: TranslationSettings, request: SubtitleTranslationRequest) async throws -> [TranslationBatchOutput]
    func generateBrief(settings: TranslationSettings, cues: [SubtitleCue]) async throws -> TranslationBrief?
}

public extension SubtitleTranslationPipeline {
    var supportsConcurrentRequests: Bool { false }
    func generateBrief(settings: TranslationSettings, cues: [SubtitleCue]) async throws -> TranslationBrief? { nil }
}
