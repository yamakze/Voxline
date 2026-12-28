import AVFoundation
import Foundation
import Testing
import VoxlineCore
@testable import VoxlineMedia

@Suite("Native playback and shared subtitle timeline", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct MediaPlaybackControllerTests {
    private var videoURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VoxlineMediaTests/Fixtures/multi-audio.mov")
    }

    private func waitFor(line: UInt = #line, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw PlaybackTestError.timeout(line: line) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    nonisolated private static func videoFrameSize(url: URL) async throws -> CGSize {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        let frame = try await generator.image(at: .zero)
        return CGSize(width: frame.image.width, height: frame.image.height)
    }

    private func fixture(at url: URL, inspector: MediaInspector) async throws -> TaskMediaItem {
        let inspection = try await inspector.inspect(url)
        let track = try #require(inspection.audioTracks.last)
        let identity = try inspection.identity(audioTrackID: track.id)
        var first = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 400, sourceText: "First test subtitle")
        first.translation = .succeeded(text: "第一条测试字幕", sourceRevision: first.sourceRevision)
        var last = try SubtitleCue(id: UUID(), startMilliseconds: 400, endMilliseconds: 1000, sourceText: "Second test subtitle")
        last.translation = .succeeded(text: "第二条测试字幕", sourceRevision: last.sourceRevision)
        return TaskMediaItem(title: "VXL-015 原生播放验证样本", kind: inspection.kind,
                             source: .associated(identity),
                             status: .completed, cues: [first, last])
    }

    private func videoFixture(in directory: URL) async throws -> (MediaPlaybackController, TaskMediaItem) {
        let store = LocalMediaStore(directory: directory)
        let inspector = MediaInspector()
        let item = try await fixture(at: videoURL, inspector: inspector)
        try await store.save(mediaID: item.id, identity: #require(item.media), url: videoURL)
        return (MediaPlaybackController(mediaStore: store, inspector: inspector), item)
    }

    @Test func playbackEnhancementPreservesThePlayerAndSelection() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (controller, item) = try await videoFixture(in: directory)
        defer { controller.releaseMedia() }
        await controller.loadMedia(for: item)
        try await waitFor { controller.isReady || controller.errorMessage != nil }
        let current = try #require(controller.player?.currentItem)
        try await controller.setPlaybackEnhancement(.coreImage)
        #expect(controller.player?.currentItem === current && current.videoComposition != nil)
        #expect(controller.playbackEnhancement == .coreImage)
        controller.seek(to: 0.4, resumePlayback: true)
        try await waitFor { controller.currentTimeSeconds > 0.5 }
        try await controller.setPlaybackEnhancement(nil)
        #expect(controller.player?.currentItem === current && current.videoComposition == nil)
    }

    @Test func realVideoUsesSelectedTrackAndSynchronizesNativeControlsSeekingEndAndRelease() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (controller, item) = try await videoFixture(in: directory)
        defer { controller.releaseMedia() }
        await controller.loadMedia(for: item)
        try await waitFor { controller.isReady || controller.errorMessage != nil }
        #expect(controller.errorMessage == nil)
        #expect(controller.isReady)
        #expect(!controller.isLoading)
        #expect(controller.durationSeconds == 1)
        let player = try #require(controller.player)
        let asset = try #require(player.currentItem?.asset)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(tracks.count == 1)
        let track = try #require(tracks.first as? AVCompositionTrack)
        let segments = try await track.load(.segments)
        #expect((segments.first as? AVCompositionTrackSegment)?.sourceTrackID == item.media?.audioTrackID)
        #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
        let dimensions = try await Self.videoFrameSize(url: videoURL)
        #expect(dimensions.width > 0 && dimensions.height > 0)

        controller.setLoop(item.cues[0])
        try await waitFor { controller.isPlaying && controller.currentTimeSeconds > 0.2 }
        try await waitFor { controller.currentTimeSeconds < 0.15 && controller.isPlaying }
        #expect(controller.activeSubtitle == item.cues[0])
        player.pause()
        await player.seek(to: CMTime(value: 600, timescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero)
        try await waitFor { controller.loopedCue == nil }
        try await waitFor { abs(controller.currentTimeSeconds - 0.6) < 0.01 && controller.pausedVideoFrame != nil }
        let nativeStill = try #require(controller.pausedVideoFrame).image
        controller.seek(toMilliseconds: 400)
        try await waitFor { abs(controller.currentTimeSeconds - 0.4) < 0.01 }
        try await waitFor { controller.pausedVideoFrame.map { $0.image !== nativeStill } == true }
        #expect(controller.activeSubtitle?.id == item.cues[1].id)
        #expect(controller.completedSubtitleEndMilliseconds == 400)
        controller.seek(to: .nan)
        #expect(controller.errorMessage == nil)
        // Native controls also operate directly on this same AVPlayer.
        player.defaultRate = 0.5
        player.play()
        // Check actual progress at half speed, not just AVPlayer's requested rate.
        try await waitFor { controller.isPlaying && player.rate == 0.5 && controller.currentTimeSeconds > 0.4 }
        #expect(controller.pausedVideoFrame == nil)
        player.pause()
        try await waitFor { !controller.isPlaying && player.timeControlStatus == .paused }
        player.defaultRate = 2
        #expect(!controller.isPlaying && player.timeControlStatus == .paused)
        controller.togglePlayPause()
        try await waitFor { player.rate == 2 && controller.isPlaying }
        // Wait for the end notification, rather than a periodic sample just before the end.
        try await waitFor { controller.currentTimeSeconds == controller.durationSeconds && !controller.isPlaying }
        #expect(controller.activeSubtitle == nil && controller.completedSubtitleEndMilliseconds == 1000)
        controller.togglePlayPause()
        player.pause() // A pending replay seek must not restart playback after this pause.
        try await waitFor {
            controller.pausedVideoFrame?.time == .zero && player.timeControlStatus == .paused
        }
        #expect(!controller.isPlaying)
        controller.togglePlayPause()
        try await waitFor { controller.isPlaying && player.rate == 2 && controller.currentTimeSeconds < 0.9 }
        player.pause()
        try await waitFor { !controller.isPlaying }
        controller.seek(to: 0.2)
        try await waitFor { abs(controller.currentTimeSeconds - 0.2) < 0.01 }
        let shifted = try SubtitleTimeOffset.shifted([item.cues[1]], by: -100, withinDuration: 1000)
        controller.seek(to: 0.35)
        try await waitFor { abs(controller.currentTimeSeconds - 0.35) < 0.01 }
        #expect(controller.activeSubtitle?.id == item.cues[0].id)
        controller.updateSubtitles(shifted)
        #expect(controller.activeSubtitle?.id == item.cues[1].id)
        #expect(controller.completedSubtitleEndMilliseconds == 0)
        controller.seek(to: 0.2)
        try await waitFor { abs(controller.currentTimeSeconds - 0.2) < 0.01 }
        #expect(controller.activeSubtitle == nil) // The shifted subtitle has not started.
        controller.updateSubtitles(item.cues)
        #expect(controller.activeSubtitle?.id == item.cues[0].id)
        var revised = item.cues
        revised[0].endMilliseconds = 800
        try revised[0].replaceSourceText(with: "Edited while retaining the same timeline index")
        controller.updateSubtitles(revised)
        #expect(controller.activeSubtitle?.sourceText == revised[0].sourceText)
        controller.seek(to: 0.5)
        try await waitFor { controller.activeSubtitles.count == 2 }
        #expect(controller.activeSubtitles.map(\.id) == revised.map(\.id))
        controller.seek(to: 0.85)
        try await waitFor { abs(controller.currentTimeSeconds - 0.85) < 0.01 }
        #expect(controller.activeSubtitles.map(\.id) == [revised[1].id])
        let playerItem = try #require(player.currentItem)
        NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: playerItem,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: NSError(domain: "PlaybackTest", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Explicit playback interruption"])])
        try await waitFor { controller.errorMessage != nil }
        #expect(controller.errorMessage == "Explicit playback interruption")
        #expect(!controller.isReady && !controller.isPlaying && controller.isMediaUnavailable)
        controller.releaseMedia()
        player.play()
        try await Task.sleep(for: .milliseconds(80))
        #expect(controller.player == nil && !controller.isReady && !controller.isPlaying)
        #expect(controller.pausedVideoFrame == nil)
        #expect(controller.currentTimeSeconds == 0 && controller.durationSeconds == 0)
        #expect(controller.activeSubtitle == nil && controller.completedSubtitleEndMilliseconds == 0)
    }

    @Test func nativeSeekToEndExitsAnEarlierLoopWithoutResuming() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (controller, item) = try await videoFixture(in: directory)
        defer { controller.releaseMedia() }
        await controller.loadMedia(for: item)
        try await waitFor { controller.isReady }
        let player = try #require(controller.player)
        controller.setLoop(item.cues[0])
        try await waitFor { controller.isPlaying && controller.currentTimeSeconds > 0.05 }
        player.pause()
        let end = try #require(player.currentItem).duration
        await player.seek(to: end, toleranceBefore: .zero, toleranceAfter: .zero)
        try await waitFor { controller.loopedCue == nil && !controller.isPlaying }
        #expect(player.currentTime() == end)
        #expect(controller.currentTimeSeconds == controller.durationSeconds)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXLINE_PLAYBACK_VIDEO"] != nil))
    func interframeVideoRendersPausedSeeksAndDiscardsSupersededFrames() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["VOXLINE_PLAYBACK_VIDEO"])
        let url = URL(fileURLWithPath: path)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inspector = MediaInspector()
        let item = try await fixture(at: url, inspector: inspector)
        let store = LocalMediaStore(directory: directory)
        try await store.save(mediaID: item.id, identity: #require(item.media), url: url)
        let controller = MediaPlaybackController(mediaStore: store, inspector: inspector)
        defer { controller.releaseMedia() }
        await controller.loadMedia(for: item)
        try await waitFor { controller.isReady || controller.errorMessage != nil }
        #expect(controller.errorMessage == nil)
        var frames: [Data] = []
        for target in [3.32, 43.6, 67.24] {
            controller.seek(to: target)
            try await waitFor {
                guard let frame = controller.pausedVideoFrame else { return controller.errorMessage != nil }
                return abs(frame.time.seconds - target) < 0.1
            }
            #expect(controller.errorMessage == nil)
            let frame = try #require(controller.pausedVideoFrame)
            frames.append(try #require(frame.image.dataProvider?.data) as Data)
            #expect(abs(controller.currentTimeSeconds - target) < 0.01)
            #expect(controller.player?.timeControlStatus == .paused)
        }
        #expect(frames[0] != frames[1] && frames[1] != frames[2])
        controller.seek(to: 43.6)
        controller.seek(to: 3.32)
        try await waitFor { abs((controller.pausedVideoFrame?.time.seconds ?? -1) - 3.32) < 0.1 }
        #expect(abs(controller.currentTimeSeconds - 3.32) < 0.01)
        let nativePlayer = try #require(controller.player)
        await nativePlayer.seek(to: CMTime(seconds: 51.2, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await waitFor { abs((controller.pausedVideoFrame?.time.seconds ?? -1) - 51.2) < 0.1 }
        // A continuous drag replaces in-flight native seeks; its final exact target must win.
        for target in stride(from: 20.0, through: 60.0, by: 2) {
            nativePlayer.seek(to: CMTime(seconds: target, preferredTimescale: 600), completionHandler: { _ in })
        }
        controller.seek(to: 43.6)
        #expect(controller.currentTimeSeconds == 43.6)
        try await waitFor { abs((controller.pausedVideoFrame?.time.seconds ?? -1) - 43.6) < 0.1 }
        try await waitFor { abs(nativePlayer.currentTime().seconds - 43.6) < 0.01 }
        let settledFrameTime = try #require(controller.pausedVideoFrame).time
        try await Task.sleep(for: .milliseconds(300))
        #expect(nativePlayer.timeControlStatus == .paused)
        #expect(controller.pausedVideoFrame?.time == settledFrameTime)
        #expect(abs(nativePlayer.currentTime().seconds - 43.6) < 0.01)
        // Starting playback while a paused frame is still being prepared supersedes that work.
        controller.seek(to: 67.24)
        controller.togglePlayPause()
        try await waitFor { controller.isPlaying && nativePlayer.timeControlStatus == .playing }
        #expect(controller.currentTimeSeconds >= 67.2)
        #expect(controller.pausedVideoFrame == nil)
        nativePlayer.pause()
        controller.releaseMedia()
        #expect(controller.pausedVideoFrame == nil && controller.player == nil)
    }

    @Test func audioPreviewHasNoVideoAndFailuresAndLateLoadCannotReviveReleasedPlayer() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inspector = MediaInspector()
        let store = LocalMediaStore(directory: directory.appendingPathComponent("bookmarks"))
        let video = try await fixture(at: videoURL, inspector: inspector)
        let extractor = AudioExtractor(directory: directory.appendingPathComponent("audio"))
        let output = try await extractor.extract(mediaURL: videoURL, mediaID: video.id, identity: #require(video.media))
        let audioURL = try #require(output.chunks.first).localURL
        let audio = try await fixture(at: audioURL, inspector: inspector)
        try await store.save(mediaID: audio.id, identity: #require(audio.media), url: audioURL)
        let controller = MediaPlaybackController(mediaStore: store, inspector: inspector)
        defer { controller.releaseMedia() }
        await controller.loadMedia(for: audio)
        try await waitFor { controller.isReady || controller.errorMessage != nil }
        #expect(controller.isReady)
        #expect(try await controller.player?.currentItem?.asset.loadTracks(withMediaType: .video).isEmpty == true)
        let oldPlayer = try #require(controller.player)
        controller.releaseMedia()
        oldPlayer.play()
        try await Task.sleep(for: .milliseconds(80))
        #expect(controller.player == nil && !controller.isPlaying && !controller.isLoading)
        #expect(controller.currentTimeSeconds == 0)
        await controller.loadMedia(for: video) // No bookmark for this item.
        #expect(controller.isMediaUnavailable && !controller.isReady)
        #expect(controller.errorMessage?.isEmpty == false)
        try FileManager.default.removeItem(at: audioURL)
        try Data("corrupt media".utf8).write(to: audioURL)
        await controller.loadMedia(for: audio)
        #expect(controller.isMediaUnavailable && !controller.isReady && !controller.isLoading)
        #expect(controller.errorMessage != nil)
        let loading = Task { await controller.loadMedia(for: video) }
        await Task.yield()
        controller.releaseMedia()
        await loading.value
        #expect(controller.player == nil && !controller.isLoading && controller.errorMessage == nil)
    }
}

private enum PlaybackTestError: Error { case timeout(line: UInt) }
