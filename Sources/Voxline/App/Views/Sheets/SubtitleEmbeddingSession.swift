import Foundation
import Observation
import VoxlineCore
import VoxlineMedia

/// Shared export operation; platform sheets choose a destination and present the result.
@Observable @MainActor
final class SubtitleEmbeddingSession: VideoExportSession {
    let missingTranslationCount: Int
    private let parameters: TaskParameters?
    var selectedKind: SRTOutputKind
    init(item: TaskMediaItem, parameters: TaskParameters?, mediaStore: LocalMediaStore = .shared) {
        missingTranslationCount = item.cues.reduce(0) { $0 + ($1.hasTranslation ? 0 : 1) }
        self.parameters = parameters
        selectedKind = missingTranslationCount == 0 ? .bilingual : .source
        super.init(item: item, mediaStore: mediaStore, suffix: "embedded")
    }

    var languageTag: String { selectedKind.subtitleLanguageTag(parameters) }

    func startExport(to destination: URL, accessDirectory directory: URL, allowOverwrite: Bool,
                     temporaryFile: TemporaryExportFile? = nil) {
        export(to: destination, directory: directory, temporaryFile: temporaryFile,
               cancelledMessage: String(localized: "导出已取消。", bundle: appLocalizationBundle)) { [item, selectedKind, languageTag, mediaStore] progress in
            try await SubtitleEmbeddingExporter.export(item: item, kind: selectedKind, to: destination,
                languageTag: languageTag, allowOverwrite: allowOverwrite, mediaStore: mediaStore, progress: progress)
        }
    }
}

extension SRTOutputKind {
    func subtitleLanguageTag(_ parameters: TaskParameters?) -> String {
        let code = self == .source ? parameters?.transcription.languageCode : parameters?.translation?.targetLanguage
        return code.flatMap { $0.isEmpty ? nil : $0 } ?? "und"
    }
}
