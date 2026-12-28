@preconcurrency import AVFoundation
import SwiftUI
import Testing
@testable import VoxlineApp
import VoxlineCore
import VoxlineMedia

extension Benchmark {
    func playback() async throws {
        let (item, store) = try await videoFixture()
        let controller = MediaPlaybackController(mediaStore: store)
        defer { controller.releaseMedia() }
        let start = ContinuousClock.now
        try await measure("player.ready") {
            await controller.loadMedia(for: item)
            try await waitUntil { controller.isReady || controller.errorMessage != nil }
            try #require(controller.isReady, "\(controller.errorMessage ?? "")")
        }
        let player = try #require(controller.player)
        player.isMuted = true
        let current = try #require(player.currentItem)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        current.add(output)
        try await waitUntil { output.copyPixelBuffer(forItemTime: .zero, itemTimeForDisplay: nil) != nil }
        values["player.firstFrame.ms"] = start.duration(to: .now).milliseconds
        let track = try #require(try await current.asset.loadTracks(withMediaType: .video).first)
        let fps = Double(try await track.load(.nominalFrameRate))
        try #require(fps > 0)
        var seeks: [Double] = []
        for fraction in [0.85, 0.1, 0.75, 0.2, 0.65, 0.3, 0.55, 0.15, 0.7, 0.05] {
            let time = controller.durationSeconds * fraction
            let begin = ContinuousClock.now
            controller.seek(to: time)
            try await waitUntil {
                abs(player.currentTime().seconds - time) < 0.01 &&
                output.copyPixelBuffer(forItemTime: player.currentTime(), itemTimeForDisplay: nil) != nil
            }
            seeks.append(begin.duration(to: .now).milliseconds)
        }
        distribution("seek", milliseconds: seeks)
        var engines: [VideoEnhancement.Engine?] = [nil, .coreImage]
        if env["APPLE"] == "1" { engines.append(.apple) }
        for engine in engines {
            let key = engine.map { String(describing: $0) } ?? "original"
            try await measure(key + ".enable") { try await controller.setPlaybackEnhancement(engine) }
            try #require(await player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero))
            var samples = 0
            let began = ContinuousClock.now
            let end = min(2, controller.durationSeconds * 0.9)
            player.play()
            try await waitUntil {
                let now = player.currentTime()
                if output.hasNewPixelBuffer(forItemTime: now),
                   output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: nil) != nil { samples += 1 }
                return now.seconds >= end
            }
            player.pause()
            try #require(samples > 0)
            values[key + ".observedFPS"] = 1000 * Double(samples) / began.duration(to: .now).milliseconds
            values[key + ".unsampled.pct"] = max(0, 100 * (1 - Double(samples) / (fps * player.currentTime().seconds)))
        }
        controller.releaseMedia()
        for count in [1000, 5000, 10000, 30000] {
            let cues = try (0..<count).map { index -> SubtitleCue in
                let start = Int64(index * 1000)
                var cue = try SubtitleCue(id: UUID(), startMilliseconds: start, endMilliseconds: start + 900,
                    sourceText: "Line \(index) " + String(repeating: "sample ", count: index % 10 == 0 ? 24 : 3))
                cue.translation = .succeeded(text: "第 \(index) 句字幕", sourceRevision: cue.sourceRevision)
                return cue
            }
            let session = ProofreadingSession(previewKind: .bilingual)
            await measure("cues.\(count).index") { session.updateSubtitles(cues) }
            try #require(session.visibleCues.count == count)
            session.searchQuery = "Line 999"
            await measure("cues.\(count).searchWithDebounce") { await session.refreshSearchResults() }
            try #require(session.visibleCues.first?.id == cues[999].id)
            session.searchQuery = ""
            await session.refreshSearchResults()
            if env["UI"] == "1" { try await scroll(session, count: count) }
        }
    }

    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !ready() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(3))
        }
    }

    // A separate test window draws production cue rows without opening a user project.
    private func scroll(_ session: ProofreadingSession, count: Int) async throws {
        _ = NSApplication.shared
        let driver = ScrollDriver()
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 680, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Voxline · \(count)"
        window.contentView = NSHostingView(rootView: ScrollViewReader { proxy in
            ScrollView {
                LazyVStack {
                    ForEach(session.visibleCues) { cue in
                        ProofreadingCueRow(cue: cue, session: session, isActive: false, canRetranslate: false,
                            isTaskRunning: false, onSeek: { _ in }, onRetranslate: { _ in }, onPolish: nil, onDelete: { _ in })
                    }
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
                driver.furthestY = max(driver.furthestY, y)
            }
            .onAppear {
                driver.advance = { step in
                    proxy.scrollTo(session.visibleCues[step * (count - 1) / 120].id, anchor: .center)
                }
            }
        })
        window.orderFrontRegardless()
        let link = window.displayLink(target: driver, selector: #selector(ScrollDriver.tick))
        defer { link.invalidate(); driver.advance = nil; window.close() }
        try await waitUntil { driver.advance != nil && window.isVisible }
        link.add(to: .main, forMode: .common)
        try await waitUntil { driver.intervals.count >= 120 }
        try #require(driver.furthestY > 720)
        distribution("scroll.\(count)", milliseconds: driver.intervals)
        values["scroll.\(count).callbackFPS"] = 120000 / driver.intervals.reduce(0, +)
    }
}

@MainActor private final class ScrollDriver: NSObject {
    var furthestY: CGFloat = 0
    var advance: ((Int) -> Void)?
    var intervals = [Double]()
    private var previous: ContinuousClock.Instant?
    @objc func tick() {
        guard intervals.count < 120 else { return }
        let now = ContinuousClock.now
        if let previous { intervals.append(previous.duration(to: now).milliseconds) }
        previous = now
        advance?(intervals.count)
    }
}
