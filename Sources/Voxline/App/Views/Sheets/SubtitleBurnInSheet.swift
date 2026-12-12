#if os(macOS)
import AppKit
#else
import AVKit
#endif
import SwiftUI
import UniformTypeIdentifiers
import VoxlineCore
import VoxlineMedia

#if os(iOS)
typealias IOSSubtitleBurnInSheet = SubtitleBurnInSheet
#endif

struct SubtitleBurnInSheet: View {
    @State private var session: SubtitleBurnInSession
    #if os(macOS)
    @State private var isChoosingDestination = false
    #else
    @State private var showPreviewPlayer = false
    @State private var sharingFile: TemporaryExportFile?
    #endif

    init(item: TaskMediaItem) {
        _session = State(initialValue: SubtitleBurnInSession(item: item))
    }

    init(session: SubtitleBurnInSession) { _session = State(initialValue: session) }

    private var isBusy: Bool {
        #if os(macOS)
        session.isPreparing || session.isExporting || isChoosingDestination
        #else
        session.isPreparing || session.isExporting
        #endif
    }

    var body: some View {
        ModalSheetScaffold(title: L("烧录字幕视频"), icon: "flame", width: 820) {
            bodyContent
        } footerLeading: {
            #if os(macOS)
            if session.isPreparing || session.isExporting {
                Button(L("停止")) { session.cancel() }
                Text(session.isExporting ? L("正在烧录 \(Int(session.progress * 100))%") : L("正在准备画面…")).font(.caption)
            }
            #else
            VideoExportDismissButton(export: .burnIn(session))
            #endif
        } footerTrailing: {
            #if os(macOS)
            VideoExportDismissButton(export: .burnIn(session)).disabled(session.isPreparing || isChoosingDestination)
            Button(L("烧录并导出"), action: startExport)
                .buttonStyle(.borderedProminent)
                .disabled(session.previewImage == nil || isBusy)
            #else
            if let file = session.temporaryExport {
                Button { sharingFile = file } label: { Label(L("分享视频"), systemImage: "square.and.arrow.up") }
            }
            #endif
        }
        #if os(iOS)
        .sheet(isPresented: $showPreviewPlayer) {
            if let url = session.exportedURL { IOSExportVideoPreview(url: url, retainedFile: session.temporaryExport) }
        }
        .sheet(item: $sharingFile) { file in ShareActivitySheet(activityItems: [file.url], retainedFile: file) }
        #endif
        .interactiveDismissDisabled(session.isExporting)
        .onDisappear { VideoExportShelf.shared.dismiss(.burnIn(session)) }
    }

    @ViewBuilder
    private var bodyContent: some View {
        #if os(macOS)
        VStack(spacing: 16) {
            HStack(alignment: .top, spacing: 20) {
                VStack(spacing: 10) {
                    if let previewImage = session.previewImage {
                        Image(nsImage: NSImage(cgImage: previewImage, size: .zero)).resizable().scaledToFit()
                            .frame(width: 400, height: 240).background(.black)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 0.8))
                    } else {
                        ContentUnavailableView(L("输出预览"), systemImage: "film", description: Text(L("选择字幕和输出设置，生成实际合成画面。")))
                            .frame(width: 400, height: 240)
                            .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    BurnInPreviewCuePicker(options: session.previewOptions, selection: $session.previewCueID).disabled(isBusy)
                    Button(session.isPreparing ? L("正在生成预览…") : L("更新预览")) { session.refreshPreview() }.disabled(isBusy)
                    if let plan = session.plan {
                        Text("\(Int(plan.renderSize.width)) × \(Int(plan.renderSize.height)) · \(1 / plan.videoComposition.frameDuration.seconds, specifier: "%.2f") fps")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Form {
                    Picker(L("字幕"), selection: $session.options.kind) {
                        Text(L("原文")).tag(SRTOutputKind.source)
                        Text(L("译文")).tag(SRTOutputKind.translation)
                        Text(L("双语")).tag(SRTOutputKind.bilingual)
                    }
                    Picker(L("编码"), selection: $session.options.codec) {
                        ForEach(BurnInCodec.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Picker(L("质量"), selection: $session.options.quality) {
                        ForEach(BurnInQuality.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    LabeledContent(L("字号")) {
                        HStack {
                            Text("\(Int(session.options.fontSize)) pt").font(.body.monospacedDigit())
                            Spacer()
                            Stepper("", value: $session.options.fontSize, in: 16...72, step: 2).labelsHidden()
                        }
                    }
                }
                .disabled(isBusy)
                .frame(width: 340)
            }
            if let errorMessage = session.errorMessage { Text(errorMessage).foregroundStyle(.red).textSelection(.enabled) }
            if session.isExporting { ProgressView(value: session.progress) }
            if let exportedURL = session.exportedURL {
                Label(L("已导出：\(exportedURL.lastPathComponent)"), systemImage: "checkmark.circle.fill")
                Button(L("在 Finder 中显示")) { NSWorkspace.shared.activateFileViewerSelecting([exportedURL]) }
            }
        }
        .padding(20)
        #else
        ScrollView {
            VStack(spacing: 16) {
                VStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12).fill(.black).aspectRatio(16 / 9, contentMode: .fit)
                        if let previewImage = session.previewImage {
                            Image(uiImage: UIImage(cgImage: previewImage)).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 12))
                        } else {
                            VStack(spacing: 8) {
                                Image(systemName: "film").font(.system(size: 32)).foregroundStyle(.white.opacity(0.6))
                                Text(session.isPreparing ? L("正在生成预览…") : L("轻点生成画面预览")).font(.caption).foregroundStyle(.white.opacity(0.8))
                            }
                        }
                        if session.isPreparing {
                            Color.black.opacity(0.4).clipShape(RoundedRectangle(cornerRadius: 12))
                            ProgressView().tint(.white)
                        }
                    }
                    .frame(maxHeight: 220)

                    HStack {
                        Text(L("预览字幕")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        Spacer()
                        Button { session.refreshPreview() } label: { Label(L("刷新预览"), systemImage: "arrow.clockwise").font(.caption2.weight(.medium)) }
                            .buttonStyle(.bordered).controlSize(.mini).disabled(isBusy)
                    }
                    BurnInPreviewCuePicker(options: session.previewOptions, selection: $session.previewCueID).disabled(isBusy)
                    if let plan = session.plan {
                        Text("\(Int(plan.renderSize.width)) × \(Int(plan.renderSize.height)) • \(1 / plan.videoComposition.frameDuration.seconds, specifier: "%.2f") fps")
                            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                .padding(14).background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))

                VStack(spacing: 14) {
                    Picker(L("字幕类型"), selection: $session.options.kind) {
                        Text(L("原文")).tag(SRTOutputKind.source)
                        Text(L("译文")).tag(SRTOutputKind.translation)
                        Text(L("双语")).tag(SRTOutputKind.bilingual)
                    }
                    .pickerStyle(.segmented)

                    HStack(spacing: 12) {
                        iosMenuPicker(title: L("视频编码"), value: session.options.codec.label) {
                            Picker(L("视频编码"), selection: $session.options.codec) { ForEach(BurnInCodec.allCases, id: \.self) { Text($0.label).tag($0) } }
                        }
                        iosMenuPicker(title: L("画面质量"), value: session.options.quality.label) {
                            Picker(L("画面质量"), selection: $session.options.quality) { ForEach(BurnInQuality.allCases, id: \.self) { Text($0.label).tag($0) } }
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(L("字幕字号")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int(session.options.fontSize)) pt").font(.caption.monospacedDigit().bold())
                        }
                        Slider(value: $session.options.fontSize, in: 20...60, step: 2)
                    }
                }
                .disabled(isBusy)
                .padding(14).background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))

                VStack(spacing: 12) {
                    if let errorMessage = session.errorMessage { InlineBanner(errorMessage, tone: .error, icon: "exclamationmark.circle") }
                    if session.isExporting {
                        VStack(spacing: 8) {
                            ProgressView(value: session.progress)
                            HStack {
                                Text(String(format: L("正在导出 %.0f%%"), locale: .current, session.progress * 100)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                Spacer()
                                Button(L("取消")) { session.cancel() }.font(.caption).foregroundStyle(.red)
                            }
                        }
                    } else if let file = session.temporaryExport {
                        Label(L("导出完成"), systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.subheadline.bold())
                        HStack(spacing: 12) {
                            Button { showPreviewPlayer = true } label: { Label(L("预览视频"), systemImage: "play.circle") }.buttonStyle(.bordered)
                            Button { sharingFile = file } label: { Label(L("保存或分享"), systemImage: "square.and.arrow.up") }.buttonStyle(.borderedProminent)
                        }
                    } else {
                        Button(action: startExport) {
                            Label(L("开始烧录导出"), systemImage: "arrow.down.circle.fill").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 4)
                        }
                        .buttonStyle(.borderedProminent).disabled(isBusy)
                    }
                }
                .padding(14).background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
            }
            .padding()
        }
        #endif
    }

    #if os(iOS)
    private func iosMenuPicker<Content: View>(title: String, value: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            Menu(content: content) {
                HStack {
                    Text(value).font(.subheadline).lineLimit(1).minimumScaleFactor(0.85).foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    #endif

    private func startExport() {
        #if os(macOS)
        guard !isBusy else { return }
        isChoosingDestination = true
        Task { @MainActor in
            defer { isChoosingDestination = false }
            guard let url = await MacExportDestinationPicker.choose(suggestedName: session.fileName, contentType: .mpeg4Movie) else { return }
            session.startExport(to: url, accessDirectory: url, allowOverwrite: true)
        }
        #else
        do {
            let file = try TemporaryExportFile(fileName: session.fileName)
            session.startExport(to: file.url, accessDirectory: file.directory, allowOverwrite: true, temporaryFile: file)
        } catch { session.errorMessage = error.localizedDescription }
        #endif
    }
}
