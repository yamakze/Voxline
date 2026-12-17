import Foundation
import Testing
import VoxlineCore
@testable import VoxlineMedia

@Suite("Device-local media associations")
struct MediaAssociationTests {
    private enum ReassociationCase: Sendable {
        case renamedIdenticalFile
        case alternateAudioTrack
        case replacedContent
        case shorterPlaybackMedia
    }

    @Test(arguments: [
        ReassociationCase.renamedIdenticalFile,
        .alternateAudioTrack,
        .replacedContent,
        .shorterPlaybackMedia
    ])
    private func reassociationPreservesExistingSubtitles(scenario: ReassociationCase) throws {
        var project = TaskMediaItem(title: "Movie", kind: .video, source: .unassociated)
        let original = try MediaIdentity(fileName: "original.mp4", byteCount: 123,
                                         fingerprint: String(repeating: "a", count: 64),
                                         durationMilliseconds: 5000, audioTrackID: 2)
        try project.associateMedia(original)
        project.cues = [try SubtitleCue(id: UUID(), startMilliseconds: 100, endMilliseconds: 900, sourceText: "Edited")]
        let expectedCues = project.cues

        let replacement = switch scenario {
        case .renamedIdenticalFile:
            try MediaIdentity(fileName: "renamed.mp4", byteCount: 123, fingerprint: original.fingerprint,
                              durationMilliseconds: 5000, audioTrackID: 2)
        case .alternateAudioTrack:
            try MediaIdentity(fileName: "other.mp4", byteCount: 123, fingerprint: original.fingerprint,
                              durationMilliseconds: 5000, audioTrackID: 3)
        case .replacedContent:
            try MediaIdentity(fileName: "other.mp4", byteCount: 123, fingerprint: String(repeating: "b", count: 64),
                              durationMilliseconds: 5000, audioTrackID: 2)
        case .shorterPlaybackMedia:
            try MediaIdentity(fileName: "short.mov", byteCount: 123, fingerprint: original.fingerprint,
                              durationMilliseconds: 500, audioTrackID: 1)
        }
        try project.associateMedia(replacement)
        #expect(project.media == replacement)
        #expect(project.cues == expectedCues)
    }

    @Test func missingAssociationAndCorruptRecordAreDifferentStates() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = LocalMediaStore(directory: directory)
        let id = UUID()
        let media = try MediaIdentity(fileName: "video.mp4", byteCount: 123, fingerprint: String(repeating: "a", count: 64),
                                      durationMilliseconds: 5000, audioTrackID: 1)
        #expect(try await store.resolve(mediaID: id, identity: media) == nil)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "video.mp4")
        try Data([1]).write(to: source)
        try await store.save(mediaID: id, identity: media, url: source)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let record = try #require(files.first { $0.pathExtension == "json" })
        try Data("corrupt".utf8).write(to: record)
        await #expect(throws: DecodingError.self) { try await store.resolve(mediaID: id, identity: media) }
    }

    @Test func unsupportedAndBrokenInputsNeverProduceMediaIdentity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inspector = MediaInspector()
        await #expect(throws: MediaAccessError.unsupportedFormat) { try await inspector.inspect(directory.appendingPathComponent("video.mkv")) }
        let empty = directory.appendingPathComponent("empty.mp4")
        try Data().write(to: empty)
        await #expect(throws: MediaAccessError.invalidFile) { try await inspector.inspect(empty) }
        let corrupt = directory.appendingPathComponent("broken.mov")
        try Data("not a movie".utf8).write(to: corrupt)
        await #expect(throws: (any Error).self) { try await inspector.inspect(corrupt) }
    }
}
