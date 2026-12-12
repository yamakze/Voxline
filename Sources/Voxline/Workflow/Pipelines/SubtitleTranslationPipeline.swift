import VoxlineCore
import VoxlineTranslation

public protocol SubtitleTranslationPipeline: Sendable {
    var supportsConcurrentRequests: Bool { get }
    func translate(settings: TranslationSettings, request: SubtitleTranslationRequest) async throws -> [TranslationBatchOutput]
}

public extension SubtitleTranslationPipeline {
    var supportsConcurrentRequests: Bool { false }
}
