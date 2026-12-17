import Foundation
import VoxlineCore
import VoxlineMedia

/// Only device-owned records and derived data are addressed here; source and export URLs are never inputs.
public struct TaskResourceCleanup: Sendable {
    private let applicationSupport: URL
    private let audio: URL
    private let transcription: URL

    public init(applicationSupport: URL = .applicationSupportDirectory, caches: URL = .cachesDirectory) {
        self.applicationSupport = applicationSupport
        audio = caches.appendingPathComponent(AudioExtractor.directoryPath, isDirectory: true)
        transcription = caches.appendingPathComponent(TranscriptionEvidenceCodec.directoryPath, isDirectory: true)
    }

    func removeResources(ids: Set<UUID>, retaining otherTasks: [ProcessingTask]) -> [String] {
        let retained = otherTasks.flatMap(\.items).filter { ids.contains($0.id) }
        let removable = ids.subtracting(retained.filter { $0.media == nil }.map(\.id))
        guard !removable.isEmpty else { return [] }
        var failures = LocalMediaStore.removeAssociations(ids: removable, applicationSupport: applicationSupport, retaining: retained)
        for id in ids.subtracting(retained.map(\.id)) {
            let targets = [audio, transcription].map { $0.appendingPathComponent(id.uuidString, isDirectory: true) }
            for target in targets {
                do { try FileManager.default.removeItem(at: target) }
                catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
                catch { failures.append("\(target.path)：\(error.localizedDescription)") }
            }
        }

        return failures
    }
}

public enum TaskDeletionError: Error, LocalizedError {
    case cleanupFailed([String])
    public var errorDescription: String? {
        switch self {
        case .cleanupFailed(let failures):
            String(localized: "缓存清理未完成：\n", bundle: voxlineLocalizationBundle) + failures.joined(separator: "\n")
        }
    }
}
