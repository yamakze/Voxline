import Foundation

/// Bijective normalization between logical iCloud Drive file URLs and evicted `.name.icloud` placeholders.
public enum UbiquitousPath {
    public enum Presence: Equatable, Sendable {
        case downloaded
        case placeholder(URL)
        case missing
    }

    public static func isPlaceholder(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return name.hasPrefix(".") && name.hasSuffix(".icloud") && name.count > 8
    }

    /// Maps `dir/.foo.ext.icloud` to `dir/foo.ext`; leaves non-placeholder URLs standardized.
    public static func logicalURL(for url: URL) -> URL {
        let standardized = url.standardizedFileURL
        guard isPlaceholder(standardized) else { return standardized }
        let name = standardized.lastPathComponent
        let inner = String(name.dropFirst().dropLast(7))
        return standardized.deletingLastPathComponent().appendingPathComponent(inner).standardizedFileURL
    }

    /// Maps `dir/foo.ext` to `dir/.foo.ext.icloud`; idempotent on existing placeholder URLs.
    public static func placeholderURL(for url: URL) -> URL {
        let standardized = url.standardizedFileURL
        guard !isPlaceholder(standardized) else { return standardized }
        return standardized.deletingLastPathComponent()
            .appendingPathComponent(".\(standardized.lastPathComponent).icloud")
            .standardizedFileURL
    }

    /// Classifies a logical file URL without triggering a synchronous FileProvider materialization.
    public static func presence(of logicalURL: URL) -> Presence {
        let logical = self.logicalURL(for: logicalURL)
        var fresh = logical
        fresh.removeAllCachedResourceValues()
        if FileManager.default.fileExists(atPath: logical.path) {
            if let values = try? fresh.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
               values.isUbiquitousItem == true,
               values.ubiquitousItemDownloadingStatus != .current {
                return .placeholder(logical)
            }
            return .downloaded
        }
        let placeholder = placeholderURL(for: logical)
        if FileManager.default.fileExists(atPath: placeholder.path) {
            return .placeholder(placeholder)
        }
        return .missing
    }
}
