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
}
