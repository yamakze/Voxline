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

    @Test func audioExtractorGapAlignmentMaintainsCacheMonotonicityAcross500RandomStreams() {
        // Explicit counterexample from review: previous chunk ended at frame 1001, next packet starts at 1004.
        #expect(AudioExtractor.resolveGap(expectedFrame: 1001, packetStart: 1004, hasOpenChunk: true) == .bridgeSilence(3))
        #expect(AudioExtractor.resolveGap(expectedFrame: 1001, packetStart: 1008, hasOpenChunk: true) == .splitChunk)

        var state: UInt64 = 0xA0D1_0001
        func nextInt(_ range: ClosedRange<Int64>) -> Int64 {
            state ^= state >> 12; state ^= state << 25; state ^= state >> 27
            let v = state &* 2_685_821_657_736_338_717
            return range.lowerBound + Int64(v % UInt64(range.upperBound - range.lowerBound + 1))
        }

        let maxChunkFrames: Int64 = 120 * 16_000
        for _ in 0..<500 {
            var chunks: [(start: Int64, count: Int64)] = []
            var chunkStart: Int64 = 0
            var chunkFrames: Int64 = 0
            var hasOpen = false
            var expectedFrame: Int64?
            var cursor: Int64 = nextInt(0...31)

            func finish() {
                guard hasOpen, chunkFrames > 0 else { return }
                chunks.append((chunkStart, chunkFrames))
                chunkFrames = 0
                hasOpen = false
            }

            let packetCount = Int(nextInt(5...40))
            for _ in 0..<packetCount {
                let gapKind = nextInt(0...5)
                let gap: Int64 = switch gapKind {
                case 0, 1: 0
                case 2, 3: nextInt(2...15) // sub-millisecond jitter
                case 4: nextInt(16...200)
                default: nextInt(201...4000)
                }
                let packetStart = (expectedFrame ?? cursor) + gap
                let playable = nextInt(1...4096)

                if let expected = expectedFrame, packetStart > expected + 1 {
                    switch AudioExtractor.resolveGap(expectedFrame: expected, packetStart: packetStart, hasOpenChunk: hasOpen) {
                    case .bridgeSilence(let silence):
                        chunkFrames += Int64(silence)
                    case .splitChunk:
                        finish()
                    }
                }
                var offset: Int64 = 0
                while offset < playable {
                    if !hasOpen {
                        let rawStart = packetStart + offset
                        let lead = rawStart % 16
                        chunkStart = rawStart - lead
                        chunkFrames = lead
                        hasOpen = true
                    }
                    let count = min(playable - offset, maxChunkFrames - chunkFrames)
                    offset += count
                    chunkFrames += count
                    if chunkFrames == maxChunkFrames { finish() }
                }
                expectedFrame = packetStart + playable
                cursor = packetStart + playable
            }
            finish()

            // Verify AudioExtractor's exact cache invariant holds for every chunk.
            var previousEnd: Int64 = 0
            for chunk in chunks {
                #expect(chunk.start % 16 == 0)
                #expect(chunk.start >= previousEnd)
                #expect(chunk.count > 0 && chunk.count <= maxChunkFrames)
                previousEnd = chunk.start + chunk.count
            }
        }
    }
}
