#if os(iOS)
import AVKit
import MediaPlayer
import OSLog
import SwiftUI
import VoxlineMedia

struct IOSPlaybackSubtitles: View {
    let playback: MediaPlaybackController
    let session: ProofreadingSession

    var body: some View {
        if !playback.activeSubtitles.isEmpty {
            PlayerSubtitleOverlayView(cues: playback.activeSubtitles, previewKind: session.previewKind,
                                      horizontalInset: 16, edgeInset: 40)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: AppearanceManager.shared.playerPosition == .top ? .top : .bottom)
        }
    }
}

struct IOSProofreadingPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    let coordinator: Coordinator
    let session: ProofreadingSession

    func makeCoordinator() -> Coordinator { coordinator }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.delegate = context.coordinator
        controller.player = player
        controller.loadViewIfNeeded()
        if let overlay = controller.contentOverlayView {
            // Keep the observed subtitle view inside AVKit during full-screen transitions.
            let host = UIHostingController(rootView: IOSPlaybackSubtitles(playback: coordinator.playback, session: session))
            controller.addChild(host)
            host.view.backgroundColor = .clear
            host.view.isUserInteractionEnabled = false
            host.view.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(host.view)
            NSLayoutConstraint.activate([
                host.view.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
                host.view.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
                host.view.topAnchor.constraint(equalTo: overlay.topAnchor),
                host.view.bottomAnchor.constraint(equalTo: overlay.bottomAnchor)
            ])
            host.didMove(toParent: controller)
        }
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        let shouldRelease = coordinator.isFullScreen && coordinator.playback.player === controller.player
        controller.delegate = nil
        controller.player = nil
        coordinator.isFullScreen = false
        if shouldRelease { coordinator.playback.releaseMedia() }
    }

    @MainActor final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        let playback = MediaPlaybackController()
        var isFullScreen = false

        nonisolated func playerViewController(_ playerViewController: AVPlayerViewController,
                                              willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
            MainActor.assumeIsolated {
                isFullScreen = true
                _ = coordinator.animate(alongsideTransition: nil) { [weak self] transition in
                    self?.isFullScreen = !transition.isCancelled
                }
            }
        }

        nonisolated func playerViewController(_ playerViewController: AVPlayerViewController,
                                              willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
            MainActor.assumeIsolated {
                _ = coordinator.animate(alongsideTransition: nil) { [weak self] transition in
                    self?.isFullScreen = transition.isCancelled
                }
            }
        }
    }
}

extension AVPlayerItem {
    // AVKit publishes transport state and handles remote commands. Supply only the missing metadata.
    @MainActor func publishProofreadingInfo(title: String, taskTitle: String, video: Bool) async {
        let existingArtwork = nowPlayingInfo?[MPMediaItemPropertyArtwork]
        if nowPlayingInfo?[MPMediaItemPropertyTitle] as? String == title,
           nowPlayingInfo?[MPMediaItemPropertyArtist] as? String == taskTitle,
           !video || existingArtwork != nil {
            return
        }
        var info = nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = title
        info[MPMediaItemPropertyArtist] = taskTitle
        nowPlayingInfo = info
        guard video, existingArtwork == nil else { return }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 600, height: 600)
        do {
            let seconds = try await asset.load(.duration).seconds
            let target = seconds.isFinite && seconds > 0 ? min(1, seconds / 2) : 0
            let frame = try await generator.image(at: CMTime(seconds: target, preferredTimescale: 600))
            try Task.checkCancellation()
            let image = UIImage(cgImage: frame.image)
            var updated = nowPlayingInfo ?? info
            updated[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            nowPlayingInfo = updated
        } catch {
            guard !Task.isCancelled else { return }
            Logger(subsystem: "dev.voxline.app", category: "NowPlaying")
                .warning("Video artwork unavailable: \(error.localizedDescription)")
        }
    }
}
#endif
