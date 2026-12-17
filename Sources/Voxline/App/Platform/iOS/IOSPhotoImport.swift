#if os(iOS)
import Foundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Copies a video selected from Photos into an app-owned subdirectory so bookmarks survive restarts
/// while keeping the original display filename intact.
struct ImportedPhotoVideo: Transferable, Sendable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let container = try Self.makeContainerDirectory()
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let base = received.file.deletingPathExtension().lastPathComponent
            let name = "\(base.isEmpty ? "video" : base).\(ext)"
            let target = container.appendingPathComponent(name)
            try FileManager.default.copyItem(at: received.file, to: target)
            return Self(url: target)
        }
    }

    private static func makeContainerDirectory() throws -> URL {
        let directory = URL.applicationSupportDirectory
            .appendingPathComponent("Voxline/ImportedPhotos", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

enum IOSPhotoVideoLoader {
    static func importVideos(from items: [PhotosPickerItem]) async -> (urls: [URL], errors: [String]) {
        var urls: [URL] = []
        var errors: [String] = []
        for item in items {
            if Task.isCancelled { break }
            do {
                if let imported = try await item.loadTransferable(type: ImportedPhotoVideo.self) {
                    urls.append(imported.url)
                } else {
                    errors.append(String(localized: "无法从相册读取所选视频。", bundle: appLocalizationBundle))
                }
            } catch is CancellationError {
                break
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        return (urls, errors)
    }

    static func cleanupImported(_ urls: some Sequence<URL>) {
        for url in urls {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }
}
#endif
