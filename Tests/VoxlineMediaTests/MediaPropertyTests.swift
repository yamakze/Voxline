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

    @Test func managedMediaSurvivesUntilItsFinalAssociationIsDeleted() async throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let managed = ManagedMediaStore(applicationSupport: support)
        let url = try managed.createLeasedContainer().url.appending(path: "clip.mp4")
        try Data([1]).write(to: url)
        let identity = try MediaIdentity(fileName: "clip.mp4", byteCount: 1, fingerprint: String(repeating: "a", count: 64),
                                         durationMilliseconds: 1000, audioTrackID: 1)
        let store = LocalMediaStore(directory: support.appending(path: LocalMediaStore.directoryPath), managedMedia: managed)
        let first = UUID(), second = UUID()
        for id in [first, second] { try await store.save(mediaID: id, identity: identity, url: url) }
        let replacement = try managed.createLeasedContainer().url.appending(path: "clip.mp4")
        try Data([1]).write(to: replacement)
        await #expect(throws: CocoaError.self) {
            try await store.relink(mediaID: first, identity: identity, url: replacement) {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        let restored = try #require(try await store.resolve(mediaID: first, identity: identity))
        #expect(restored.url.standardizedFileURL == url.standardizedFileURL)
        // Successful relink keeps `url` while `second` still references it, then reclaims `url` once `second` also relinks.
        try await store.relink(mediaID: first, identity: identity, url: replacement) {}
        #expect(FileManager.default.fileExists(atPath: url.path))
        try await store.relink(mediaID: second, identity: identity, url: replacement) {}
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(FileManager.default.fileExists(atPath: replacement.path))
        #expect(LocalMediaStore.removeAssociations(ids: [first], applicationSupport: support).isEmpty)
        #expect(FileManager.default.fileExists(atPath: replacement.path))
        #expect(LocalMediaStore.removeAssociations(ids: [second], applicationSupport: support).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: replacement.path))
    }

    @Test func subMillisecondGapBridgesOnlyWhenRoundingWouldOverlap() {
        // Explicit counterexample from review: previous chunk ended at frame 1001, next packet starts at 1004.
        #expect(AudioExtractor.resolveGap(expectedFrame: 1001, packetStart: 1004, hasOpenChunk: true) == .bridgeSilence(3))
        #expect(AudioExtractor.resolveGap(expectedFrame: 1001, packetStart: 1008, hasOpenChunk: true) == .splitChunk)
    }

    @Test func managedContainerRemovalRespectsLeasesAndPreservesBookmarksOnFailureOrSiblingID() async throws {
        let support = FileManager.default.temporaryDirectory.appending(path: "voxline-lease-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        let managed = ManagedMediaStore(applicationSupport: support)
        let store = LocalMediaStore(directory: support.appending(path: LocalMediaStore.directoryPath), managedMedia: managed)

        let containerA = try managed.createLeasedContainer().url
        let fileA = containerA.appending(path: "a.mp4")
        try Data("video-a".utf8).write(to: fileA)

        let containerB = try managed.createLeasedContainer().url
        let fileB = containerB.appending(path: "b.mp4")
        try Data("video-b".utf8).write(to: fileB)

        let sharedMediaID = UUID()
        let idA = try MediaIdentity(fileName: "a.mp4", byteCount: 7, fingerprint: String(repeating: "1", count: 64),
                                    durationMilliseconds: 2_000, audioTrackID: 1)
        let idB = try MediaIdentity(fileName: "b.mp4", byteCount: 7, fingerprint: String(repeating: "2", count: 64),
                                    durationMilliseconds: 2_000, audioTrackID: 1)
        try await store.save(mediaID: sharedMediaID, identity: idA, url: fileA)
        try await store.save(mediaID: sharedMediaID, identity: idB, url: fileB)

        let snapshot = try LocalMediaStore.inspectAssociations(applicationSupport: support, managedMedia: managed)
        #expect(snapshot.warnings.isEmpty)
        #expect(snapshot.records.count == 2)
        let recordA = try #require(snapshot.records.first { $0.managedContainer?.standardizedFileURL == containerA.standardizedFileURL })

        // Active RAII lease blocks container deletion and keeps bookmarks untouched.
        do {
            let lease = try #require(managed.acquireLease(for: fileA))
            #expect(managed.isContainerActive(containerA))
            let blocked = LocalMediaStore.removeManagedContainer(containerA, associationRecords: [recordA.recordURL],
                                                                 applicationSupport: support, managedMedia: managed)
            #expect(!blocked.removedContainer)
            #expect(blocked.fileFailure != nil)
            #expect(FileManager.default.fileExists(atPath: fileA.path))
            #expect(FileManager.default.fileExists(atPath: recordA.recordURL.path))
            lease.release()
            lease.release() // idempotent
        }
        #expect(!managed.isContainerActive(containerA))

        // Removing containerA deletes only containerA and recordA, leaving same-mediaID containerB & recordB intact.
        let removed = LocalMediaStore.removeManagedContainer(containerA, associationRecords: [recordA.recordURL],
                                                             applicationSupport: support, managedMedia: managed)
        #expect(removed.removedContainer)
        #expect(removed.removedAssociationCount == 1)
        #expect(removed.fileFailure == nil && removed.associationFailures.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: containerA.path))
        #expect(FileManager.default.fileExists(atPath: fileB.path))
        let resolvedB = try await store.resolve(mediaID: sharedMediaID, identity: idB)
        #expect(resolvedB?.url.standardizedFileURL == fileB.standardizedFileURL)

        // Removing an external non-managed file is rejected.
        let external = support.appending(path: "external.mp4")
        try Data("external".utf8).write(to: external)
        let rejected = LocalMediaStore.removeManagedContainer(external, associationRecords: [],
                                                              applicationSupport: support, managedMedia: managed)
        #expect(!rejected.removedContainer)
        #expect(FileManager.default.fileExists(atPath: external.path))
    }
}
