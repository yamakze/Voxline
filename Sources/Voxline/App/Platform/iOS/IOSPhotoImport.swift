#if os(iOS)
import Foundation
import PhotosUI
import VoxlineMedia
import SwiftUI
import UniformTypeIdentifiers

/// Copies a video selected from Photos into an app-owned subdirectory so bookmarks survive restarts
/// while keeping the original display filename intact.
struct ImportedPhotoVideo: Transferable, Sendable {
    let source: MediaImportSource

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let (container, lease) = try ManagedMediaStore.shared.createLeasedContainer()
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let base = received.file.deletingPathExtension().lastPathComponent
            let name = "\(base.isEmpty ? "video" : base).\(ext)"
            let target = container.appendingPathComponent(name)
            do { try FileManager.default.copyItem(at: received.file, to: target) }
            catch { ManagedMediaStore.shared.discard([target]); throw error }
            return Self(source: .init(url: target, lease: lease))
        }
    }

}

enum IOSPhotoVideoLoader {
    static func importVideos(from items: [PhotosPickerItem]) async -> (sources: [MediaImportSource], errors: [String]) {
        var sources: [MediaImportSource] = []
        var errors: [String] = []
        for item in items {
            if Task.isCancelled { break }
            do {
                if let imported = try await item.loadTransferable(type: ImportedPhotoVideo.self) {
                    sources.append(imported.source)
                } else {
                    errors.append(String(localized: "无法从相册读取所选视频。", bundle: appLocalizationBundle))
                }
            } catch is CancellationError {
                break
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        return (sources, errors)
    }

}
#endif
