@preconcurrency import AVFoundation
import SwiftUI
import VoxlineCore
import VoxlineMedia

struct VideoExportPanel: View {
    @Bindable var session: MediaExportSession
    let source: AVAsset?

    var body: some View {
        #if os(macOS)
        HStack(alignment: .top, spacing: 22) {
            ScrollView { VideoExportPreview(session: session, source: source) }.frame(width: 422)
            Form { VideoExportControls(session: session) }.formStyle(.grouped)
        }
        .padding(18).frame(height: 496)
        #else
        ScrollView {
            VStack(spacing: 18) {
                VideoExportPreview(session: session, source: source)
                VideoExportControls(session: session)
            }
            .padding()
        }
        #endif
    }
}

private struct VideoExportPreview: View {
    @Bindable var session: MediaExportSession
    let source: AVAsset?
    @State private var sourceError: String?
    private var busy: Bool { session.busy }

    var body: some View {
        VStack(spacing: 12) {
            VideoExportCanvas(session: session, source: source, sourceError: $sourceError)
            VideoExportTimelineRow(session: session)
            if !session.item.cues.isEmpty {
                BurnInPreviewCuePicker(options: session.previewOptions, selection: $session.previewCueID).disabled(busy)
            }
            if session.enhancing { comparisonControls }
            if let sourceError, session.previewImage == nil, session.errorMessage == nil {
                Text(sourceError).font(.caption).foregroundStyle(.secondary)
            }
            if session.isExporting {
                VideoExportProgress(session: session, label: L("正在导出视频…"))
            }
            if let error = session.errorMessage { Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled) }
            #if os(macOS)
            if let url = session.exportedURL { ExportedMovie(url: url) }
            #else
            if let file = session.temporaryExport { MoviePreviewButton(title: L("预览视频"), file: file) }
            #endif
        }
    }

    private var comparisonControls: some View {
        VStack(spacing: 12) {
            Picker(L("预览缩放"), selection: $session.zoom) {
                Text(L("适应窗口")).tag(MediaExportSession.Zoom.fit)
                Text(verbatim: "100%").tag(MediaExportSession.Zoom.actual)
                Text(verbatim: "200%").tag(MediaExportSession.Zoom.double)
            }.labelsHidden().pickerStyle(.segmented).disabled(busy)
            if let plan = session.plan {
                Text("\(Int(plan.sourceSize.width)) × \(Int(plan.sourceSize.height)) → \(Int(plan.renderSize.width)) × \(Int(plan.renderSize.height)) · \(1 / plan.videoComposition.frameDuration.seconds, specifier: "%.2f") fps")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if session.enhancementError == .modelRequired || session.enhancementError == .modelDownloadFailed {
                Button(L("下载 Apple 模型并预览")) { session.refreshPreview(downloadModel: true) }.disabled(busy)
            } else if let sample = session.sample {
                VStack(spacing: 4) {
                    #if os(macOS)
                    Button(L("预览视频")) { NSWorkspace.shared.open(sample.file.url) }
                    #else
                    MoviePreviewButton(title: L("预览视频"), file: sample.file)
                    #endif
                    Text(L("预计用时约 \(TimecodeFormatter.formatDuration(seconds: sample.estimatedSeconds))")).font(.caption)
                }
            } else if session.previewImage != nil {
                Button(L("试算 5 秒")) { session.renderSample() }.disabled(busy || session.plan == nil)
            }
        }
    }
}

private struct VideoExportTimelineRow: View {
    @Bindable var session: MediaExportSession

    var body: some View {
        HStack {
            Text(TimecodeFormatter.formatDuration(seconds: session.position)).monospacedDigit()
            Slider(value: $session.position, in: 0...max(0.001, Double((session.item.media?.durationMilliseconds ?? 0) - 1) / 1000))
                .accessibilityLabel(L("预览时间"))
            Button(L("更新预览")) { session.refreshPreview() }
                .disabled(session.passthrough || (session.incomplete && session.video.subtitles != .none))
        }.disabled(session.busy)
    }
}

private struct VideoExportCanvas: View {
    let session: MediaExportSession
    let source: AVAsset?
    @Binding var sourceError: String?
    @State private var sourceImage: CGImage?
    @State private var generator: AVAssetImageGenerator?

    var body: some View {
        Color.black.aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if session.enhancing, let image = session.previewImage, let original = session.originalImage {
                    FrameComparison(original: original, enhanced: image, zoom: session.zoom).id(session.zoom)
                } else if let image = session.previewImage ?? sourceImage {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                } else if !session.isPreparing {
                    Label(L("输出预览"), systemImage: "film").foregroundStyle(.white.secondary)
                }
            }
            .overlay(alignment: .top) {
                HStack {
                    if session.previewImage == nil && sourceImage != nil || session.enhancing && session.previewImage != nil {
                        Text(L("原画"))
                    }
                    Spacer()
                    if session.previewImage != nil { Text(session.enhancing ? L("增强") : L("烧录字幕")) }
                }
                .font(.caption.bold()).foregroundStyle(.white).shadow(radius: 3).padding(10).allowsHitTesting(false)
            }
            .overlay(alignment: .bottom) {
                if session.video.subtitles == .embedded && !session.incomplete && !session.previewCues.isEmpty {
                    subtitlePreview.multilineTextAlignment(.center).foregroundStyle(.white)
                        .padding(6).background(.black.opacity(0.65), in: .rect(cornerRadius: 4)).padding(10)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if let progress = session.sampleProgress {
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                        .font(.headline.monospacedDigit()).foregroundStyle(.white)
                        .padding(10).background(.black.opacity(0.7), in: Capsule())
                } else if session.isPreparing { ProgressView().tint(.white) }
            }
            .clipShape(.rect(cornerRadius: 10))
            .task(id: session.previewTime) {
                guard let source else {
                    if sourceImage != nil { sourceImage = nil }
                    if sourceError != nil { sourceError = nil }
                    return
                }
                let time = CMTime(value: session.previewTime, timescale: 1000)
                do {
                    try await Task.sleep(for: .milliseconds(140))
                    let active: AVAssetImageGenerator
                    if let existing = generator, existing.asset === source {
                        active = existing
                    } else {
                        let created = AVAssetImageGenerator(asset: source)
                        created.maximumSize = CGSize(width: 1280, height: 720)
                        created.appliesPreferredTrackTransform = true
                        created.requestedTimeToleranceBefore = .zero
                        created.requestedTimeToleranceAfter = .zero
                        generator = created
                        active = created
                    }
                    let frame = try await withTaskCancellationHandler {
                        try await active.image(at: time)
                    } onCancel: { active.cancelAllCGImageGeneration() }
                    try Task.checkCancellation()
                    sourceImage = frame.image
                    if sourceError != nil { sourceError = nil }
                } catch {
                    if !Task.isCancelled { sourceError = error.localizedDescription }
                }
            }
    }

    private var subtitlePreview: Text {
        do {
            return Text(try session.previewCues.map { try SubtitleExporter.subtitleText(for: $0, kind: session.kind) }.joined(separator: "\n"))
        } catch { return Text(error.localizedDescription) }
    }
}

private struct VideoExportControls: View {
    @Bindable var session: MediaExportSession
    private var busy: Bool { session.busy }

    var body: some View {
        Group {
            if !session.item.cues.isEmpty {
                Section {
                    SubtitleKindPicker(title: L("字幕"), selection: $session.kind).pickerStyle(.segmented)
                    Picker(L("字幕输出"), selection: $session.video.subtitles) {
                        Text(L("内封字幕")).tag(BurnInOptions.EnhancedVideo.Subtitles.embedded)
                        Text(L("烧录字幕")).tag(BurnInOptions.EnhancedVideo.Subtitles.burnedIn)
                        Text(L("无字幕")).tag(BurnInOptions.EnhancedVideo.Subtitles.none).disabled(!session.enhancing)
                    }.pickerStyle(.segmented)
                    Toggle(L("画质增强"), isOn: $session.enhancing)
                }
            }
            Section {
                if session.passthrough {
                    LabeledContent(L("编码"), value: L("保留原编码"))
                } else {
                    Picker(L("编码"), selection: $session.codec) {
                        ForEach(BurnInCodec.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                }
                if session.video.subtitles == .burnedIn {
                    Stepper(L("字号") + "  \(Int(session.fontSize)) pt", value: $session.fontSize, in: 16...72)
                    if !session.enhancing {
                        Picker(L("质量"), selection: $session.quality) {
                            ForEach(BurnInQuality.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                    }
                } else if session.video.subtitles == .embedded {
                    LabeledContent(L("字幕语言"), value: session.languageTag)
                    if session.passthrough {
                        Text(L("内封字幕可在播放器中开关，音视频无需重新编码。"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                #if os(iOS)
                TextField(L("输出文件名"), text: $session.fileName)
                #endif
            }
            if session.enhancing { Section { enhancementControls } }
        }.disabled(busy)
    }

    @ViewBuilder private var enhancementControls: some View {
        Picker(L("增强引擎"), selection: $session.video.settings.engine) {
            Text(verbatim: "Core Image").tag(VideoEnhancement.Engine.coreImage)
            Text(L("Apple 超分")).tag(VideoEnhancement.Engine.apple).disabled(VideoEnhancement.appleScales.isEmpty)
        }
        .onChange(of: session.video.settings.engine) { _, engine in
            if engine == .apple, let first = VideoEnhancement.appleScales.first { session.video.settings.scale = first }
            if engine == .coreImage { session.video.settings.scale = 2 }
        }
        if VideoEnhancement.appleScales.isEmpty {
            Text(L("Apple 超分需要支持的设备和 macOS 26 或 iOS 26。")).font(.caption).foregroundStyle(.secondary)
        }
        Picker(L("放大倍率"), selection: $session.video.settings.scale) {
            ForEach(session.video.settings.engine == .apple ? VideoEnhancement.appleScales : [1, 2], id: \.self) {
                Text(verbatim: "\($0)×").tag($0)
            }
        }.pickerStyle(.segmented)
        if session.video.settings.engine == .coreImage {
            adjustment(L("降噪"), $session.video.settings.noiseReduction, 0...0.1)
            adjustment(L("锐化"), $session.video.settings.sharpness, 0...1.5)
            adjustment(L("对比度"), $session.video.settings.contrast, 0.75...1.25)
            adjustment(L("饱和度"), $session.video.settings.saturation, 0...1.5)
        } else {
            Toggle(L("Apple 逐帧图像模式"), isOn: $session.video.settings.appleImageMode)
            Text(L("默认使用视频模型。逐帧处理可能出现闪烁。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        Toggle(L("智能补帧至 60 fps"), isOn: $session.video.settings.interpolate).disabled(!VideoEnhancement.supportsInterpolation)
        if !VideoEnhancement.supportsInterpolation {
            Text(L("当前设备或系统不支持智能补帧。")).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func adjustment(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(minWidth: 54, alignment: .leading)
            Slider(value: value, in: range).accessibilityLabel(title)
            Text(value.wrappedValue, format: .number.precision(.fractionLength(2...3))).font(.caption.monospacedDigit())
        }
    }
}

/// Keep both images in the same output-pixel coordinates while dragging either side.
private struct FrameComparison: View {
    let original: CGImage
    let enhanced: CGImage
    let zoom: MediaExportSession.Zoom
    @Environment(\.displayScale) private var displayScale
    @State private var split: CGFloat = 0.5
    @State private var pan = CGSize.zero
    @GestureState private var drag: DragGesture.Value?

    var body: some View {
        GeometryReader { geometry in
            let viewport = geometry.size
            let width = CGFloat(enhanced.width), height = CGFloat(enhanced.height)
            let scale = zoom == .fit ? min(viewport.width / width, viewport.height / height) : CGFloat(zoom.rawValue) / displayScale
            let size = CGSize(width: width * scale, height: height * scale)
            let movingDivider = zoom == .fit || abs((drag?.startLocation.x ?? 0) - viewport.width * split) <= 22
            let delta = movingDivider ? CGSize.zero : (drag?.translation ?? .zero)
            let offset = clampedOffset(delta, size: size, viewport: viewport)
            let x = movingDivider ? drag?.location.x : nil
            let visibleX = min(viewport.width, max(0, x ?? viewport.width * split))
            ZStack {
                Image(decorative: enhanced, scale: 1).resizable()
                    .frame(width: size.width, height: size.height).offset(offset)
                Image(decorative: original, scale: 1).resizable()
                    .frame(width: size.width, height: size.height).offset(offset)
                    .frame(width: viewport.width, height: viewport.height)
                    .mask(alignment: .leading) { Rectangle().frame(width: visibleX) }
                Rectangle().fill(.white).frame(width: 1, height: viewport.height)
                    .overlay { Image(systemName: "arrow.left.and.right.circle.fill").font(.title2).foregroundStyle(.white, .black) }
                    .position(x: visibleX, y: viewport.height / 2)
            }
            .frame(width: viewport.width, height: viewport.height).clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($drag) { value, state, _ in state = value }
                .onEnded { value in
                    if zoom == .fit || abs(value.startLocation.x - viewport.width * split) <= 22 {
                        split = min(1, max(0, value.location.x / viewport.width))
                    } else {
                        pan = clampedOffset(value.translation, size: size, viewport: viewport)
                    }
                })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L("原画与增强对比"))
            .accessibilityValue(Text(Double(split), format: .percent))
            .accessibilityAdjustableAction { direction in
                split = min(1, max(0, split + (direction == .increment ? 0.1 : -0.1)))
            }
        }
    }

    private func clampedOffset(_ delta: CGSize, size: CGSize, viewport: CGSize) -> CGSize {
        let x = max(0, (size.width - viewport.width) / 2)
        let y = max(0, (size.height - viewport.height) / 2)
        return CGSize(width: min(x, max(-x, pan.width + delta.width)),
                      height: min(y, max(-y, pan.height + delta.height)))
    }
}
