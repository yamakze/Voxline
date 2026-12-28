#if os(macOS)
import AVKit
import SwiftUI
import VoxlineMedia

/// The AppKit player surface keeps macOS 15 playback independent of _AVKit_SwiftUI metadata.
struct NativeVideoPlayer: NSViewRepresentable {
    let player: AVPlayer
    let pausedFrame: CGImage?
    let isVideo: Bool
    let playback: MediaPlaybackController
    let session: ProofreadingSession

    func makeCoordinator() -> NSHostingView<MacPlaybackSubtitles> {
        let host = PlayerOverlayHost(rootView: MacPlaybackSubtitles(playback: playback, session: session, visible: isVideo))
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        return host
    }

    func makeNSView(context: Context) -> PausedFramePlayerView {
        let view = PausedFramePlayerView()
        // Rely on native AVKit transport controls instead of custom scrubbers or speed bars; proofreading-only tools stay outside the player.
        view.controlsStyle = .inline
        // Full screen is enabled only for video proofreading; audio keeps the inline waveform layout.
        view.showsFullScreenToggleButton = isVideo
        // AVKit takes its content overlay into full screen along with the existing player.
        if let container = view.contentOverlayView {
            let host = context.coordinator
            container.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                host.topAnchor.constraint(equalTo: container.topAnchor),
                host.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
        }
        view.showsSharingServiceButton = false
        // Proofreading seeks while paused; Live Text retains a separately analysed frame.
        view.allowsVideoFrameAnalysis = false
        view.player = player
        view.pausedFrame = pausedFrame
        return view
    }

    func updateNSView(_ view: PausedFramePlayerView, context: Context) {
        if view.player !== player { view.player = player }
        view.showsFullScreenToggleButton = isVideo
        context.coordinator.rootView = MacPlaybackSubtitles(playback: playback, session: session, visible: isVideo)
        view.pausedFrame = pausedFrame
    }

    static func dismantleNSView(_ view: PausedFramePlayerView, coordinator: NSHostingView<MacPlaybackSubtitles>) {
        coordinator.removeFromSuperview()
        view.pausedFrame = nil
        view.player = nil
    }
}

struct MacPlaybackSubtitles: View {
    let playback: MediaPlaybackController
    let session: ProofreadingSession
    let visible: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if visible, !playback.activeSubtitles.isEmpty {
            let top = AppearanceManager.shared.playerPosition == .top
            PlayerSubtitleOverlayView(cues: playback.activeSubtitles, previewKind: session.previewKind,
                                      horizontalInset: 24, edgeInset: top ? 20 : 56)
                .transition(reduceMotion ? .identity : .opacity)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: top ? .top : .bottom)
        }
    }
}

private final class PlayerOverlayHost<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class PausedFramePlayerView: AVPlayerView, AVPlayerViewDelegate {
    private let stillLayer = CALayer()
    private var isFullScreen = false

    var pausedFrame: CGImage? {
        didSet {
            guard pausedFrame !== oldValue else { return }
            updateStillLayer()
            needsLayout = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        delegate = self
        stillLayer.contentsGravity = .resize
        stillLayer.zPosition = -1
        stillLayer.isHidden = true
        if let overlay = contentOverlayView {
            overlay.wantsLayer = true
            overlay.layer?.insertSublayer(stillLayer, at: 0)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        updateStillLayer()
    }

    nonisolated func playerViewWillEnterFullScreen(_ playerView: AVPlayerView) {
        MainActor.assumeIsolated {
            isFullScreen = true
            updateStillLayer()
        }
    }

    nonisolated func playerViewDidExitFullScreen(_ playerView: AVPlayerView) {
        MainActor.assumeIsolated {
            isFullScreen = false
            updateStillLayer()
        }
    }

    private func updateStillLayer() {
        guard let overlay = contentOverlayView else { return }
        // AVKit moves contentOverlayView into its own full-screen window; skip inline frame placement there.
        let inline = !isFullScreen && overlay.isDescendant(of: self)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stillLayer.contents = inline ? pausedFrame : nil
        stillLayer.isHidden = !inline || pausedFrame == nil
        if inline { stillLayer.frame = overlay.convert(videoBounds, from: self) }
        CATransaction.commit()
    }
}

#endif
