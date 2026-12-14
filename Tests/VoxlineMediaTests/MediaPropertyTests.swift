import Foundation
import Testing
@testable import VoxlineCore
@testable import VoxlineMedia

private struct MockCloudResolver: CloudOriginalMediaResolver {
    let mapping: [String: URL]
    func resolveOriginal(for identity: MediaIdentity) async throws -> URL? {
        mapping[identity.fingerprint]
    }
}

@Suite("Media store, placeholder, and audio invariants")
struct MediaPropertyTests {
    @Test func scopedBookmarksIsolateDuplicatedItemsSharingMediaIDAndFallbackToCloudOriginal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxline-media-prop-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = LocalMediaStore(directory: root.appendingPathComponent("Bookmarks", isDirectory: true))
        let sharedMediaID = UUID()

        // 25 distinct media identities sharing the exact same item.id (e.g. duplicated tasks).
        var pairs: [(MediaIdentity, URL)] = []
        for i in 0..<25 {
            let fileURL = root.appendingPathComponent("clip-\(i).mp4")
            try Data("payload-\(i)".utf8).write(to: fileURL)
            let fp = String(format: "%064x", i + 1)
            let id = try MediaIdentity(fileName: fileURL.lastPathComponent, byteCount: Int64(i + 100),
                                       fingerprint: fp, durationMilliseconds: 5_000, audioTrackID: Int32((i % 3) + 1))
            try await store.save(mediaID: sharedMediaID, identity: id, url: fileURL)
            pairs.append((id, fileURL))
        }

        // Every identity MUST resolve back to its exact own file without cross-contamination.
        for (identity, expectedURL) in pairs {
            let resolved = try await store.resolve(mediaID: sharedMediaID, identity: identity)
            #expect(resolved?.url.standardizedFileURL == expectedURL.standardizedFileURL)
            #expect(resolved?.isCloudOriginal == false)
        }

        // Cloud original fallback when no local bookmark exists.
        let cloudFile = root.appendingPathComponent("cloud-original.mp4")
        try Data("cloud-data".utf8).write(to: cloudFile)
        let foreignFP = String(repeating: "c", count: 64)
        let foreignIdentity = try MediaIdentity(fileName: "cloud-original.mp4", byteCount: 10,
                                                fingerprint: foreignFP, durationMilliseconds: 4_000, audioTrackID: 1)
        await store.setCloudOriginalResolver(MockCloudResolver(mapping: [foreignFP: cloudFile]))
        let fallback = try await store.resolve(mediaID: UUID(), identity: foreignIdentity)
        #expect(fallback?.url.standardizedFileURL == cloudFile.standardizedFileURL)
        #expect(fallback?.isCloudOriginal == true)
    }

    @Test func mediaInspectorRejectsEvictedICloudPlaceholdersImmediately() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxline-icloud-guard-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let inspector = MediaInspector()
        for i in 0..<30 {
            let logical = root.appendingPathComponent("video \(i).mp4")
            let placeholder = root.appendingPathComponent(".video \(i).mp4.icloud")
            try Data("stub".utf8).write(to: placeholder)
            await #expect(throws: MediaAccessError.cloudDownloadRequired(logical.lastPathComponent)) {
                _ = try await inspector.inspect(logical)
            }
            await #expect(throws: MediaAccessError.cloudDownloadRequired(logical.lastPathComponent)) {
                _ = try await inspector.inspect(placeholder)
            }
        }
    }

    @Test func legacyBookmarkIdentityMismatchFallsBackToCloudOriginalWithoutThrowing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxline-legacy-bm-\(UUID())", isDirectory: true)
        let bookmarkDir = root.appendingPathComponent("Bookmarks", isDirectory: true)
        try FileManager.default.createDirectory(at: bookmarkDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let oldFile = root.appendingPathComponent("old.mp4")
        let cloudFile = root.appendingPathComponent("new-cloud.mp4")
        try Data("old-bytes".utf8).write(to: oldFile)
        try Data("cloud-bytes".utf8).write(to: cloudFile)

        let mediaID = UUID()
        let oldID = try MediaIdentity(fileName: "old.mp4", byteCount: 9, fingerprint: String(repeating: "a", count: 64),
                                      durationMilliseconds: 3_000, audioTrackID: 1)
        let newID = try MediaIdentity(fileName: "new-cloud.mp4", byteCount: 11, fingerprint: String(repeating: "b", count: 64),
                                      durationMilliseconds: 4_000, audioTrackID: 2)

        // Write a valid legacy <mediaID>.json bookmark pointing to oldID.
        #if os(macOS)
        let bookmarkOptions: URL.BookmarkCreationOptions = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
        #else
        let bookmarkOptions: URL.BookmarkCreationOptions = [.minimalBookmark]
        #endif
        let bookmarkData = try oldFile.bookmarkData(options: bookmarkOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
        struct LegacyPayload: Encodable {
            let formatVersion: Int
            let projectID: UUID
            let identity: MediaIdentity
            let bookmark: Data
        }
        let legacyURL = bookmarkDir.appendingPathComponent(mediaID.uuidString).appendingPathExtension("json")
        try JSONEncoder().encode(LegacyPayload(formatVersion: 1, projectID: mediaID, identity: oldID, bookmark: bookmarkData))
            .write(to: legacyURL, options: .atomic)

        let store = LocalMediaStore(directory: bookmarkDir)
        await store.setCloudOriginalResolver(MockCloudResolver(mapping: [newID.fingerprint: cloudFile]))

        // Legacy mismatch MUST fall back to cloud original instead of throwing invalidBookmark.
        let resolvedNew = try await store.resolve(mediaID: mediaID, identity: newID)
        #expect(resolvedNew?.url.standardizedFileURL == cloudFile.standardizedFileURL)
        #expect(resolvedNew?.isCloudOriginal == true)

        // Matching legacy identity still resolves locally.
        let resolvedOld = try await store.resolve(mediaID: mediaID, identity: oldID)
        #expect(resolvedOld?.url.standardizedFileURL == oldFile.standardizedFileURL)
        #expect(resolvedOld?.isCloudOriginal == false)

        // Corrupt/mismatched SCOPED record MUST still fail explicitly.
        let scopedURL = bookmarkDir.appendingPathComponent("\(mediaID.uuidString)-\(newID.fingerprint)-\(newID.audioTrackID)")
            .appendingPathExtension("json")
        try JSONEncoder().encode(LegacyPayload(formatVersion: 1, projectID: mediaID, identity: oldID, bookmark: bookmarkData))
            .write(to: scopedURL, options: .atomic)
        await #expect(throws: MediaAccessError.invalidBookmark) {
            _ = try await store.resolve(mediaID: mediaID, identity: newID)
        }
    }

    @Test func subMillisecondGapBridgesOnlyWhenRoundingWouldOverlap() {
        // Explicit counterexample from review: previous chunk ended at frame 1001, next packet starts at 1004.
        #expect(AudioExtractor.resolveGap(expectedFrame: 1001, packetStart: 1004, hasOpenChunk: true) == .bridgeSilence(3))
        #expect(AudioExtractor.resolveGap(expectedFrame: 1001, packetStart: 1008, hasOpenChunk: true) == .splitChunk)
    }
}
