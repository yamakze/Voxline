import Foundation
import VoxlineCore

public struct ResolvedMediaBookmark: Sendable {
    public let url: URL
    public let isStale: Bool
    public let isCloudOriginal: Bool

    public init(url: URL, isStale: Bool, isCloudOriginal: Bool = false) {
        self.url = url
        self.isStale = isStale
        self.isCloudOriginal = isCloudOriginal
    }
}

/// Optional fallback provider registered by the sync coordinator to resolve synced original media.
public protocol CloudOriginalMediaResolver: Sendable {
    func resolveOriginal(for identity: MediaIdentity) async throws -> URL?
}

/// Device-local access records associate media with files on this device.
public actor LocalMediaStore {
    public static let directoryPath = "Voxline/MediaAssociations"
    public static let shared = LocalMediaStore()
    private let directory: URL?
    private var cloudResolver: (any CloudOriginalMediaResolver)?

    public init(directory: URL? = nil) { self.directory = directory }

    public func setCloudOriginalResolver(_ resolver: (any CloudOriginalMediaResolver)?) {
        cloudResolver = resolver
    }

    public func save(mediaID: UUID, identity: MediaIdentity, url: URL) throws {
        try identity.validate()
        let accessStarted = url.startAccessingSecurityScopedResource()
        defer { if accessStarted { url.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
        #else
        let options: URL.BookmarkCreationOptions = [.minimalBookmark]
        #endif
        let bookmark = try url.bookmarkData(options: options,
                                            includingResourceValuesForKeys: nil, relativeTo: nil)
        let record = MediaBookmarkRecord(formatVersion: 1, mediaID: mediaID, identity: identity, bookmark: bookmark)
        let target = try scopedRecordURL(mediaID: mediaID, identity: identity)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: target, options: .atomic)
    }

    public func resolve(mediaID: UUID, identity: MediaIdentity) async throws -> ResolvedMediaBookmark? {
        if let local = try resolveLocal(mediaID: mediaID, identity: identity) {
            return local
        }
        if let cloudURL = try await cloudResolver?.resolveOriginal(for: identity) {
            return ResolvedMediaBookmark(url: cloudURL, isStale: false, isCloudOriginal: true)
        }
        return nil
    }

    private func resolveLocal(mediaID: UUID, identity: MediaIdentity) throws -> ResolvedMediaBookmark? {
        let scopedURL = try scopedRecordURL(mediaID: mediaID, identity: identity)
        let legacyURL = try legacyRecordURL(mediaID: mediaID)
        let loaded: (data: Data, isLegacy: Bool)?
        do {
            loaded = (try Data(contentsOf: scopedURL), false)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            do {
                loaded = (try Data(contentsOf: legacyURL), true)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                loaded = nil
            }
        }
        guard let (data, isLegacy) = loaded else { return nil }
        let record = try JSONDecoder().decode(MediaBookmarkRecord.self, from: data)
        try record.identity.validate()
        guard record.formatVersion == 1, record.mediaID == mediaID, !record.bookmark.isEmpty else {
            throw MediaAccessError.invalidBookmark
        }
        guard record.identity.matchesContent(of: identity) else {
            // Legacy bookmarks are keyed only by mediaID; when the synced item switches to a different
            // file or audio track, treat the stale legacy record as a miss so cloud fallback can run.
            if isLegacy { return nil }
            throw MediaAccessError.invalidBookmark
        }
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = [.withoutUI]
        #endif
        let url: URL
        do {
            url = try URL(resolvingBookmarkData: record.bookmark, options: options,
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            throw MediaAccessError.missingFile(identity.fileName)
        } catch {
            throw MediaAccessError.invalidBookmark
        }
        return ResolvedMediaBookmark(url: url, isStale: stale, isCloudOriginal: false)
    }

    private func baseDirectory() throws -> URL {
        if let directory { return directory }
        return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                           appropriateFor: nil, create: true)
            .appendingPathComponent(Self.directoryPath, isDirectory: true)
    }

    public static func recordPrefix(_ mediaID: UUID) -> String { mediaID.uuidString + "-" }

    /// Resolves a bookmark record without UI and returns its per-item managed container if it lives under `managedRoots`.
    public nonisolated static func managedContainerDirectory(inRecordFile file: URL, managedRoots: [URL]) -> URL? {
        guard let data = try? Data(contentsOf: file),
              let record = try? JSONDecoder().decode(MediaBookmarkRecord.self, from: data),
              !record.bookmark.isEmpty else { return nil }
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = [.withoutUI]
        #endif
        guard let target = try? URL(resolvingBookmarkData: record.bookmark, options: options,
                                    relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        let parent = target.deletingLastPathComponent().standardizedFileURL
        let root = parent.deletingLastPathComponent().standardizedFileURL
        guard managedRoots.contains(where: { $0.standardizedFileURL == root }) else { return nil }
        return parent
    }

    private func scopedRecordURL(mediaID: UUID, identity: MediaIdentity) throws -> URL {
        try baseDirectory()
            .appendingPathComponent("\(Self.recordPrefix(mediaID))\(identity.fingerprint)-\(identity.audioTrackID)")
            .appendingPathExtension("json")
    }

    private func legacyRecordURL(mediaID: UUID) throws -> URL {
        try baseDirectory().appendingPathComponent(mediaID.uuidString).appendingPathExtension("json")
    }
}

private struct MediaBookmarkRecord: Codable {
    let formatVersion: Int
    let mediaID: UUID
    let identity: MediaIdentity
    let bookmark: Data

    private enum CodingKeys: String, CodingKey {
        case formatVersion
        case mediaID = "projectID"
        case identity
        case bookmark
    }
}
