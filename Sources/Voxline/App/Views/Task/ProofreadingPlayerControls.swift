import SwiftUI
import VoxlineMedia
#if os(macOS)
import AppKit
#else
import AVKit
#endif

struct PlaybackRateMenu: View {
    let playback: MediaPlaybackController
    var compact = false
    var audioTrackID: Int32?

    var body: some View {
        Menu {
            if let audioTrackID { Text(L("轨 \(audioTrackID)")); Divider() }
            ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0] as [Float], id: \.self) { speed in
                Button(speed == 1.0 && !compact ? L("1.0x (正常)") : String(format: "%.3gx", speed)) { playback.setRate(speed) }
            }
        } label: {
            Text(compact ? String(format: "%.3gx", playback.playbackRate) : String(format: "%.2fx", playback.playbackRate))
                .font(compact ? .caption2.bold() : .system(size: 11, weight: .semibold, design: .monospaced))
                .padding(.horizontal, compact ? 8 : 7).padding(.vertical, compact ? 5 : 2.5)
                .background(Color.secondary.opacity(compact ? 0.12 : 0.10), in: .capsule)
                .overlay { if !compact { Capsule().strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8) } }
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        #else
        .buttonStyle(.plain)
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityLabel(L("播放速度"))
        .accessibilityValue(String(format: "%.3gx", playback.playbackRate))
        #endif
        .menuIndicator(.hidden)
    }
}

struct ProofreadingPlayerControls: View {
    @Bindable var playback: MediaPlaybackController
    var style: Style = .card
    var audioTrackID: Int32?

    enum Style {
        case card
        #if os(macOS)
        case docked
        #endif
    }

    var body: some View {
        switch style {
        case .card: cardContent
        #if os(macOS)
        case .docked: dockedContent
        #endif
        }
    }

    private var cardContent: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                PlaybackCurrentTime(playback: playback).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                PlaybackProgressSlider(playback: playback, minimumDuration: 0.1).accessibilityLabel(L("播放进度")).tint(Color.voxlineAccent).disabled(!playback.isReady)
                Text(playback.formattedDuration).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)

            HStack(spacing: 6) {
                #if os(iOS)
                PlaybackRoutePicker().frame(width: 44, height: 44)
                Spacer(minLength: 0)
                #endif
                Button { playback.seekRelative(by: -5) } label: { Image(systemName: "gobackward.5").font(.title3).frame(width: 44, height: 44) }
                    .accessibilityLabel(L("快退 5 秒"))
                Button { playback.togglePlayPause() } label: {
                    Image(systemName: playback.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 38)).foregroundStyle(Color.voxlineAccent).frame(width: 44, height: 44)
                }
                .accessibilityLabel(playback.isPlaying ? L("暂停") : L("播放"))
                Button { playback.seekRelative(by: 5) } label: { Image(systemName: "goforward.5").font(.title3).frame(width: 44, height: 44) }
                    .accessibilityLabel(L("快进 5 秒"))
                #if os(iOS)
                Spacer(minLength: 0)
                Button { playback.toggleMute() } label: {
                    Image(systemName: playback.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(playback.isMuted ? L("取消静音") : L("静音"))
                #endif
            }
            .padding(.horizontal, 8)
            .buttonStyle(.plain).disabled(!playback.isReady)
        }
        .padding(.vertical, 4).background(Color.secondary.opacity(0.05))
    }

    #if os(macOS)
    private var dockedContent: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                dockedTransport
                dockedTime.fixedSize()
                dockedProgress.frame(minWidth: 70)
                PlaybackRateMenu(playback: playback, audioTrackID: audioTrackID)
                volumeControl
                fullscreenButton
            }
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    PlaybackCurrentTime(playback: playback).font(.system(size: 10, weight: .semibold, design: .monospaced))
                    dockedProgress
                    Text(playback.formattedDuration).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    dockedTransport
                    Spacer(minLength: 4)
                    PlaybackRateMenu(playback: playback, audioTrackID: audioTrackID)
                    volumeControl
                    fullscreenButton
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background { Color(nsColor: .windowBackgroundColor).opacity(0.8).background(.regularMaterial) }
        .overlay(alignment: .top) { Rectangle().fill(Color(nsColor: .separatorColor).opacity(0.4)).frame(height: 1) }
        .disabled(!playback.isReady)
    }

    private var dockedTransport: some View {
        HStack(spacing: 10) {
            Button { playback.setLoop(playback.loopedCue == nil ? playback.activeSubtitle : nil) } label: {
                Image(systemName: "repeat.1").foregroundStyle(playback.loopedCue == nil ? Color.secondary : Color.accentColor)
            }
            .buttonStyle(.plain).help(L("切换单句循环")).disabled(playback.activeSubtitle == nil && playback.loopedCue == nil)
            Button { playback.seekRelative(by: -5) } label: { Image(systemName: "gobackward.5").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary) }
                .buttonStyle(.plain).accessibilityLabel(L("快退 5 秒")).help(L("快退 5 秒"))
            Button { playback.togglePlayPause() } label: {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .bold)).foregroundStyle(.white).frame(width: 28, height: 28)
                    .background(LinearGradient(colors: [Color.voxlineAccent, Color.voxlineAccent.opacity(0.85)], startPoint: .top, endPoint: .bottom), in: .circle)
                    .shadow(color: Color.voxlineAccent.opacity(0.35), radius: 3, y: 1)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playback.isPlaying ? L("暂停") : L("播放"))
            .help(playback.isPlaying ? L("暂停") : L("播放"))
            Button { playback.seekRelative(by: 5) } label: { Image(systemName: "goforward.5").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary) }
                .buttonStyle(.plain).accessibilityLabel(L("快进 5 秒")).help(L("快进 5 秒"))
        }
        .fixedSize()
    }

    private var dockedTime: some View {
        HStack(spacing: 3) {
            PlaybackCurrentTime(playback: playback).font(.system(size: 11, weight: .semibold, design: .monospaced))
            Text("/").font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
            Text(playback.formattedDuration).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
        }
    }

    private var dockedProgress: some View {
        PlaybackProgressSlider(playback: playback).controlSize(.mini).tint(Color.voxlineAccent).accessibilityLabel(L("播放进度"))
    }

    private var volumeControl: some View {
        HStack(spacing: 4) {
            Button { playback.toggleMute() } label: {
                Image(systemName: playback.isMuted || playback.volume == 0 ? "speaker.slash.fill" : (playback.volume < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.2.fill"))
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playback.isMuted ? L("取消静音") : L("静音"))
            .help(playback.isMuted ? L("取消静音") : L("静音"))
            Slider(value: Binding(get: { Double(playback.isMuted ? 0 : playback.volume) }, set: { playback.setVolume(Float($0)) }), in: 0...1.0)
                .controlSize(.mini).frame(width: 48).accessibilityLabel(L("音量"))
        }
    }

    private var fullscreenButton: some View {
        let isFull = (NSApp.keyWindow ?? NSApp.mainWindow)?.styleMask.contains(.fullScreen) == true
        return Button { (NSApp.keyWindow ?? NSApp.mainWindow)?.toggleFullScreen(nil) } label: {
            Image(systemName: isFull ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isFull ? L("退出全屏") : L("全屏"))
        .help(isFull ? L("退出全屏") : L("全屏 (⌃⌘F)"))
    }
    #endif
}

#if os(iOS)
private struct PlaybackRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .label
        return picker
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
#endif

private struct PlaybackCurrentTime: View {
    let playback: MediaPlaybackController
    var body: some View { Text(playback.formattedCurrentTime) }
}

private struct PlaybackProgressSlider: View {
    let playback: MediaPlaybackController
    var minimumDuration: Double = 1
    @State private var isScrubbing = false
    @State private var scrubPosition: Double?
    @State private var resumeAfterScrubbing = false

    var body: some View {
        Slider(
            value: Binding(
                get: { scrubPosition ?? playback.progressTimeSeconds },
                set: { value in
                    if isScrubbing { scrubPosition = value }
                    if isScrubbing || value != playback.currentTimeSeconds { playback.seek(to: value, isScrubbing: isScrubbing) }
                }
            ),
            in: 0...max(playback.durationSeconds, minimumDuration),
            onEditingChanged: { editing in
                isScrubbing = editing
                if editing {
                    resumeAfterScrubbing = playback.isPlaying; playback.pause(); scrubPosition = playback.currentTimeSeconds
                } else if let position = scrubPosition {
                    playback.seek(to: position, resumePlayback: resumeAfterScrubbing)
                    scrubPosition = nil; resumeAfterScrubbing = false
                }
            }
        )
    }
}
