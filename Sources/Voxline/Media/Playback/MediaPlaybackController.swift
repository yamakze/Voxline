import AVFoundation
import Foundation
import Observation
import OSLog
import VoxlineCore

@Observable
@MainActor
public final class MediaPlaybackController {
    public struct SourceIdentity: Equatable, Sendable {
        public let itemID: UUID
        public let media: MediaIdentity?
        public init(item: TaskMediaItem) { itemID = item.id; media = item.media }
    }

    public struct LoadRequest: Equatable, Sendable {
        public let source: SourceIdentity
        public let localAssociationRevision: Int

        public init(source: SourceIdentity, localAssociationRevision: Int) {
            self.source = source
            self.localAssociationRevision = localAssociationRevision
        }
    }

    public private(set) var player: AVPlayer?
    public private(set) var playbackEnhancement: VideoEnhancement.Engine?
    public private(set) var changingEnhancement = false
    public private(set) var isReady = false
    public private(set) var isLoading = false
    public private(set) var isPlaying = false
    public private(set) var isMediaUnavailable = false
    public private(set) var errorMessage: String?
    public private(set) var currentTimeSeconds: Double = 0
    public private(set) var durationSeconds: Double = 0
    public private(set) var loopedCue: SubtitleCue?
    public var activeSubtitle: SubtitleCue? { activeSubtitles.last }
    public private(set) var activeSubtitles: [SubtitleCue] = []
    public private(set) var completedSubtitleEndMilliseconds: Int64 = 0

    @ObservationIgnored private var subtitles: [SubtitleCue] = []
    @ObservationIgnored private var subtitleTimeline = SubtitleTimeline(cues: [])
    @ObservationIgnored private var subtitleEndTimes: [Int64] = []
    @ObservationIgnored private var activeCueIndices: [Int]?

    private let mediaStore: LocalMediaStore
    private let inspector: MediaInspector
    private var generation = UUID()
    @ObservationIgnored private var seekID: UUID?
    private var timeObserver: Any?
    private var loopObserver: Any?
    private var itemObservation: NSKeyValueObservation?
    private var playbackObservation: NSKeyValueObservation?
    private var notificationObservers: [NSObjectProtocol] = []
    private var mediaURL: URL?
    private var mediaAccessStarted = false
    private var mediaLease: ManagedMediaLease?
    #if os(macOS)
    public private(set) var pausedVideoFrame: PausedVideoFrame?
    @ObservationIgnored private var pausedFrameSource: PausedVideoFrameSource?
    @ObservationIgnored private var pausedFrameTask: Task<Void, Never>?
    #endif
    private static let logger = Logger(subsystem: "dev.voxline.app", category: "MediaPlayback")

    public init(mediaStore: LocalMediaStore = .shared, inspector: MediaInspector = .shared) {
        self.mediaStore = mediaStore
        self.inspector = inspector
    }

    #if os(macOS)
    isolated deinit { pausedFrameTask?.cancel() }
    #endif

    public var formattedDuration: String {
        TimecodeFormatter.formatDuration(seconds: durationSeconds)
    }

    public func loadMedia(for item: TaskMediaItem) async {
        releaseMedia()
        updateSubtitles(item.cues)
        let loadID = generation
        guard let identity = item.media else {
            isMediaUnavailable = true
            errorMessage = String(localized: "尚未关联本地媒体文件。", bundle: voxlineLocalizationBundle)
            return
        }
        isLoading = true
        do {
            guard let bookmark = try await mediaStore.resolve(mediaID: item.id, identity: identity) else {
                guard generation == loadID else { return }
                isLoading = false
                isMediaUnavailable = true
                errorMessage = String(localized: "本地原文件未找到，请重新关联媒体。", bundle: voxlineLocalizationBundle)
                return
            }
            guard generation == loadID else { return }
            let accessStarted = bookmark.url.startAccessingSecurityScopedResource()
            var retainsAccess = false
            defer { if accessStarted && !retainsAccess { bookmark.url.stopAccessingSecurityScopedResource() } }
            let inspection = try await inspector.inspect(bookmark.url)
            if item.kind == .video { try inspection.requireDecodableVideo() }
            let current = try inspection.identity(audioTrackID: identity.audioTrackID)
            guard identity.matchesContent(of: current) else { throw DomainValidationError.differentMedia }
            if bookmark.isStale, !bookmark.isCloudOriginal {
                try? await mediaStore.save(mediaID: item.id, identity: identity, url: bookmark.url)
            }
            let asset = AVURLAsset(url: bookmark.url)
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            guard let audio = audioTracks.first(where: { $0.trackID == identity.audioTrackID }) else {
                throw MediaAccessError.invalidAudioTrack
            }
            // One selected audio track; source starts and video transforms share the subtitle timeline.
            let composition = AVMutableComposition()
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            #if os(macOS)
            var frameSource: PausedVideoFrameSource?
            #endif
            for track in Array(videoTracks.prefix(1)) + [audio] {
                guard let output = composition.addMutableTrack(withMediaType: track.mediaType,
                                                               preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw MediaAccessError.invalidAudioTrack
                }
                let range = try await track.load(.timeRange)
                try output.insertTimeRange(range, of: track, at: range.start)
                if track.mediaType == .video {
                    let transform = try await track.load(.preferredTransform)
                    output.preferredTransform = transform
                    #if os(macOS)
                    frameSource = PausedVideoFrameSource(url: bookmark.url, trackID: track.trackID, transform: transform)
                    #endif
                }
            }
            try Task.checkCancellation()
            guard generation == loadID else { return }
            #if os(macOS)
            pausedFrameSource = frameSource
            #endif
            durationSeconds = Double(inspection.durationMilliseconds) / 1000
            let playerItem = AVPlayerItem(asset: composition)
            #if os(iOS)
            // AVKit initiates playback directly. Configure the category before handing
            // it the player and let the system activate the session on first play.
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            #endif
            let newPlayer = AVPlayer(playerItem: playerItem)
            #if os(iOS)
            newPlayer.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
            #endif
            player = newPlayer
            mediaURL = bookmark.url
            mediaAccessStarted = accessStarted
            mediaLease = ManagedMediaStore.shared.acquireLease(for: bookmark)
            retainsAccess = true

            itemObservation = playerItem.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                let status = item.status.rawValue
                let reason = item.error?.localizedDescription
                Task { @MainActor [weak self] in
                    guard let self, self.generation == loadID else { return }
                    switch AVPlayerItem.Status(rawValue: status) {
                    case .readyToPlay:
                        self.isReady = true
                        self.isLoading = false
                    case .failed:
                        self.isReady = false
                        self.isLoading = false
                        self.isPlaying = false
                        self.isMediaUnavailable = true
                        self.errorMessage = reason ?? String(localized: "系统播放器无法播放此媒体。", bundle: voxlineLocalizationBundle)
                    default: break
                    }
                }
            }
            playbackObservation = newPlayer.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == loadID else { return }
                    self.isPlaying = player.timeControlStatus != .paused && self.isReady
                    #if os(iOS)
                    if self.isPlaying { self.audioSessionActive = true }
                    #else
                    if player.timeControlStatus != .paused {
                        self.pausedFrameTask?.cancel()
                        self.pausedFrameTask = nil
                        self.pausedVideoFrame = nil
                    } else if self.isReady, self.seekID == nil, self.pausedVideoFrame == nil {
                        // A native scrub can finish before the pause notification arrives.
                        self.syncPlayerPosition()
                    }
                    #endif
                }
            }
            notificationObservers.append(NotificationCenter.default.addObserver(
                forName: .AVPlayerItemTimeJumped, object: playerItem, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == loadID, self.seekID == nil else { return }
                    self.syncPlayerPosition()
                }
            })
            timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.generation == loadID, self.seekID == nil,
                          let seconds = self.player?.currentTime().seconds, seconds.isFinite else { return }
                    // A queued observer callback can outlive a seek; read the current native clock.
                    self.updatePlaybackTime(max(0, min(seconds, self.durationSeconds)))
                }
            }
            notificationObservers.append(NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: playerItem, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == loadID, self.seekID == nil,
                          let player = self.player, let item = player.currentItem,
                          player.currentTime() >= item.duration else { return }
                    if let cue = self.loopedCue, Double(cue.endMilliseconds) / 1000 >= self.durationSeconds {
                        self.seek(to: Double(cue.startMilliseconds) / 1000, resumePlayback: true)
                        return
                    }
                    self.setLoop(nil)
                    self.isPlaying = false
                    self.updatePlaybackTime(self.durationSeconds)
                }
            })
            notificationObservers.append(NotificationCenter.default.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime, object: playerItem, queue: .main
            ) { [weak self] notification in
                let reason = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError)?.localizedDescription
                Task { @MainActor [weak self] in
                    guard let self, self.generation == loadID else { return }
                    self.player?.pause()
                    self.isReady = false
                    self.isPlaying = false
                    self.isLoading = false
                    self.isMediaUnavailable = true
                    self.errorMessage = reason ?? String(localized: "媒体播放中断，未播放到结束。", bundle: voxlineLocalizationBundle)
                }
            })
        } catch {
            guard generation == loadID else { return }
            isLoading = false
            if error is CancellationError { return }
            isMediaUnavailable = true
            errorMessage = error.localizedDescription
        }
    }

    public func releaseMedia() {
        generation = UUID()
        seekID = nil
        #if os(macOS)
        pausedFrameTask?.cancel()
        pausedFrameTask = nil
        pausedFrameSource = nil
        pausedVideoFrame = nil
        #endif
        itemObservation?.invalidate()
        playbackObservation?.invalidate()
        itemObservation = nil
        playbackObservation = nil
        for observer in notificationObservers { NotificationCenter.default.removeObserver(observer) }
        notificationObservers = []
        player?.pause()
        if let observer = timeObserver { player?.removeTimeObserver(observer) }
        timeObserver = nil
        setLoop(nil)
        player = nil
        playbackEnhancement = nil
        if mediaAccessStarted { mediaURL?.stopAccessingSecurityScopedResource() }
        mediaURL = nil
        mediaAccessStarted = false
        mediaLease?.release()
        mediaLease = nil
        isReady = false
        isLoading = false
        isPlaying = false
        isMediaUnavailable = false
        errorMessage = nil
        currentTimeSeconds = 0
        subtitles = []
        activeSubtitles = []
        activeCueIndices = nil
        subtitleTimeline = SubtitleTimeline(cues: [])
        subtitleEndTimes = []
        completedSubtitleEndMilliseconds = 0
        durationSeconds = 0
        #if os(iOS)
        if audioSessionActive {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                audioSessionActive = false
            } catch { Self.logger.error("Cannot deactivate audio session: \(error.localizedDescription)") }
        }
        #endif
    }

    #if os(iOS)
    private var audioSessionActive = false
    #endif

    public func setPlaybackEnhancement(_ engine: VideoEnhancement.Engine?) async throws {
        guard let item = player?.currentItem, !changingEnhancement, engine != playbackEnhancement else { return }
        changingEnhancement = true
        defer { changingEnhancement = false }
        var composition: AVVideoComposition?
        if let engine {
            guard let url = mediaURL, let source = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
                  let track = try await item.asset.loadTracks(withMediaType: .video).first else { throw EnhancementError.videoRequired }
            try await VideoEnhancement.requireSDR(source)
            var options = VideoEnhancement()
            options.engine = engine
            options.scale = engine == .apple ? 2 : 1
            let instruction = try await EnhancementInstruction(track: source, sourceID: track.trackID,
                duration: item.asset.load(.duration), range: source.load(.timeRange), step: source.load(.minFrameDuration),
                nextID: nil, options: options, mode: .playback)
            composition = instruction.composition()
        }
        try Task.checkCancellation()
        guard player?.currentItem === item else { return }
        #if os(macOS)
        pausedFrameTask?.cancel()
        pausedVideoFrame = nil
        #endif
        item.videoComposition = composition
        playbackEnhancement = engine
        if player?.timeControlStatus == .paused { seek(to: currentTimeSeconds) }
    }

    public func togglePlayPause() {
        guard isReady, let player else { return }
        if player.timeControlStatus != .paused { player.pause() }
        else if currentTimeSeconds >= durationSeconds { seek(to: 0, resumePlayback: true) }
        else { player.play() }
    }

    public func setLoop(_ cue: SubtitleCue?) {
        if let loopObserver { player?.removeTimeObserver(loopObserver) }
        loopObserver = nil
        loopedCue = cue
        guard let cue, let player else { return }
        // Observe the cue boundary without shortening the timeline AVKit can scrub.
        let end = CMTime(value: cue.endMilliseconds, timescale: 1000)
        loopObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: end)], queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.loopedCue == cue, self.seekID == nil,
                      let player = self.player, player.rate > 0 else { return }
                self.seek(toMilliseconds: cue.startMilliseconds)
            }
        }
        seek(to: Double(cue.startMilliseconds) / 1000, resumePlayback: true)
    }

    public func seek(to seconds: Double, resumePlayback: Bool = false) {
        guard isReady, let player, seconds.isFinite else { return }
        let clamped = max(0, min(seconds, durationSeconds))
        if let cue = loopedCue, !cue.contains(time: clamped) { setLoop(nil) }
        let requestID = UUID()
        seekID = requestID
        updatePlaybackTime(clamped)
        #if os(macOS)
        pausedFrameTask?.cancel()
        #endif
        let time = CMTime(seconds: clamped, preferredTimescale: 60_000)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.seekID == requestID else { return }
                self.seekID = nil
                self.syncPlayerPosition()
            }
        }
        // AVPlayer keeps the requested rate while seeking. A later native pause must win.
        if resumePlayback { player.play() }
    }

    public func seek(toMilliseconds ms: Int64) { seek(to: Double(ms) / 1000) }

    /// Both native scrubbing and precise subtitle jumps settle on the player's clock.
    private func syncPlayerPosition() {
        guard let player else { return }
        let time = player.currentTime()
        guard time.isNumeric else { return }
        let seconds = max(0, min(time.seconds, durationSeconds))
        if let cue = loopedCue, !cue.contains(time: seconds),
           seconds < durationSeconds || Double(cue.endMilliseconds) / 1000 < durationSeconds {
            setLoop(nil)
        }
        updatePlaybackTime(seconds)
        #if os(macOS)
        pausedFrameTask?.cancel()
        pausedVideoFrame = nil
        guard playbackEnhancement == nil, player.timeControlStatus == .paused, let source = pausedFrameSource else { return }
        pausedFrameTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(120))
                let frame = try await source.frame(at: time)
                guard !Task.isCancelled, player.timeControlStatus == .paused, player.currentTime() == time else { return }
                self?.pausedVideoFrame = frame
            } catch is CancellationError { return }
            catch {
                // AVKit continues displaying its own frame if the interframe correction fails.
                Self.logger.error("Paused video frame unavailable: \(error.localizedDescription)")
            }
        }
        #endif
    }

    public func updateSubtitles(_ cues: [SubtitleCue]) {
        if let cue = loopedCue, !cues.contains(cue) { setLoop(nil) }
        subtitles = cues
        subtitleTimeline = SubtitleTimeline(cues: cues)
        subtitleEndTimes = cues.map(\.endMilliseconds).sorted()
        activeCueIndices = nil
        updatePlaybackTime(currentTimeSeconds)
    }

    private func updatePlaybackTime(_ seconds: Double) {
        currentTimeSeconds = seconds
        let milliseconds = Int64((seconds * 1000).rounded(.down))
        let indices = subtitleTimeline.interval(atMilliseconds: milliseconds)?.cueIndices ?? []
        if activeCueIndices != indices {
            activeCueIndices = indices
            activeSubtitles = indices.map { subtitles[$0] }
        }
        var lower = 0, upper = subtitleEndTimes.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if subtitleEndTimes[middle] <= milliseconds { lower = middle + 1 } else { upper = middle }
        }
        let completedEnd = lower > 0 ? subtitleEndTimes[lower - 1] : 0
        if completedSubtitleEndMilliseconds != completedEnd { completedSubtitleEndMilliseconds = completedEnd }
    }

}

private extension SubtitleCue {
    func contains(time seconds: Double) -> Bool {
        seconds >= Double(startMilliseconds) / 1000 && seconds < Double(endMilliseconds) / 1000
    }
}
