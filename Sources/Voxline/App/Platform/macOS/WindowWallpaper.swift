#if os(macOS)
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum WindowWallpaper {
    /// The saved JPEG stays sharp. Only the in-memory rendering is softened.
    static func render(file: URL, importing source: URL?, soften: Bool) async throws -> CGImage {
        try await Task.detached(priority: .userInitiated) {
            let scoped = source?.startAccessingSecurityScopedResource() == true
            defer { if scoped { source?.stopAccessingSecurityScopedResource() } }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2560,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let input = CGImageSourceCreateWithURL((source ?? file) as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(input, 0, options as CFDictionary) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let result: CGImage
            if soften {
                let original = CIImage(cgImage: image)
                let blurred = original.clampedToExtent().applyingGaussianBlur(sigma: Double(max(image.width, image.height)) / 160)
                guard let rendered = CIContext().createCGImage(blurred, from: original.extent) else {
                    throw CocoaError(.coderInvalidValue)
                }
                result = rendered
            } else {
                result = image
            }
            if source != nil {
                let bytes = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
                guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try (bytes as Data).write(to: file, options: .atomic)
            }
            return result
        }.value
    }
}
#endif
