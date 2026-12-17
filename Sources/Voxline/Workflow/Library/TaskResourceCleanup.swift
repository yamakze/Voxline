import Foundation
import VoxlineCore
import VoxlineMedia

/// Only device-owned records and derived data are addressed here; source and export URLs are never inputs.
public struct TaskResourceCleanup: Sendable {
    private let associations: URL
    private let audio: URL
    private let transcription: URL
    private let managedMediaRoots: [URL]

    public init(applicationSupport: URL = .applicationSupportDirectory, caches: URL = .cachesDirectory) {
        associations = applicationSupport.appendingPathComponent(LocalMediaStore.directoryPath, isDirectory: true)
        audio = caches.appendingPathComponent(AudioExtractor.directoryPath, isDirectory: true)
        transcription = caches.appendingPathComponent(TranscriptionEvidenceCodec.directoryPath, isDirectory: true)
        managedMediaRoots = [
            applicationSupport.appendingPathComponent(RemoteMediaMaterializer.directoryPath, isDirectory: true),
            applicationSupport.appendingPathComponent("Voxline/ImportedPhotos", isDirectory: true)
        ]
    }

    func removeResources(of task: ProcessingTask, retaining otherTasks: [ProcessingTask]) -> [String] {
        let retainedIDs = Set(otherTasks.flatMap { $0.items.map(\.id) })
        let removedItems = task.items.filter { !retainedIDs.contains($0.id) }
        var failures: [String] = []
        guard !removedItems.isEmpty else { return [] }
        let associationFiles: [URL]
        do { associationFiles = try FileManager.default.contentsOfDirectory(at: associations, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { associationFiles = [] }
        catch {
            failures.append("\(associations.path)：\(error.localizedDescription)")
            associationFiles = []
        }
        let retainedManagedDirs = Set(retainedIDs.flatMap { id -> [URL] in
            let prefix = LocalMediaStore.recordPrefix(id)
            let legacyName = "\(id.uuidString).json"
            return associationFiles.compactMap { file in
                guard file.pathExtension == "json",
                      file.lastPathComponent == legacyName || file.lastPathComponent.hasPrefix(prefix) else { return nil }
                return LocalMediaStore.managedContainerDirectory(inRecordFile: file, managedRoots: managedMediaRoots)
            }
        })
        for item in removedItems {
            let prefix = LocalMediaStore.recordPrefix(item.id)
            let itemRecordFiles = associationFiles.filter {
                $0.pathExtension == "json" && ($0.lastPathComponent == "\(item.id.uuidString).json" || $0.lastPathComponent.hasPrefix(prefix))
            }
            var targets = [
                audio.appendingPathComponent(item.id.uuidString, isDirectory: true),
                transcription.appendingPathComponent(item.id.uuidString, isDirectory: true),
                associations.appendingPathComponent(item.id.uuidString).appendingPathExtension("json")
            ]
            for file in itemRecordFiles {
                if let managedDir = LocalMediaStore.managedContainerDirectory(inRecordFile: file, managedRoots: managedMediaRoots),
                   !retainedManagedDirs.contains(managedDir) {
                    targets.append(managedDir)
                }
            }
            targets.append(contentsOf: itemRecordFiles)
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
