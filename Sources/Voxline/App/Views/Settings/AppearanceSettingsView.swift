import SwiftUI
import VoxlineCore
#if os(macOS)
import UniformTypeIdentifiers
#endif

public struct AppearanceSettingsView: View {
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var manager = AppearanceManager.shared
    #if os(macOS)
    @State private var choosingWallpaper = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var draftWindowOpacity: Double
    @State private var isEditingWindowOpacity = false
    #else
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var draftPlayerOpacity: Double
    @State private var isEditingPlayerOpacity = false

    public init() {
        #if os(macOS)
        _draftWindowOpacity = State(initialValue: AppearanceManager.shared.windowOpacity)
        #endif
        _draftPlayerOpacity = State(initialValue: AppearanceManager.shared.playerBackgroundOpacity)
    }

    private var previewColorScheme: ColorScheme { manager.mode.colorScheme ?? systemColorScheme }

    // These are sample subtitles. Keep both languages visible in every interface locale.
    private static let samples = Result {
        try [
            (12_000, "雨停了。", "The rain has stopped."),
            (16_320, "雨后的街道映着傍晚的灯光。", "The wet streets reflect the evening lights."),
            (21_000, "沿着河边走，好吗？", "Shall we take the river path?")
        ].map { start, source, translation in
            var cue = try SubtitleCue(id: UUID(), startMilliseconds: Int64(start),
                                      endMilliseconds: Int64(start + 3_000), sourceText: source)
            cue.translation = .succeeded(text: translation, sourceRevision: cue.sourceRevision)
            return cue
        }
    }

    public var body: some View {
        #if os(macOS)
        macOSBody
        #else
        iOSBody
        #endif
    }

    // MARK: - macOS

    #if os(macOS)
    private var macOSBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                sectionHeader(L("主题")) {
                    Button(L("恢复默认")) {
                        manager.resetTheme()
                        draftWindowOpacity = manager.windowOpacity
                    }
                    .disabled(manager.wallpaperBusy)
                    .buttonStyle(.borderless).font(.caption).foregroundStyle(.secondary)
                }
                previewMockWindow
                    .frame(height: 156).clipShape(.rect(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1))
                    .shadow(color: .black.opacity(previewColorScheme == .dark ? 0.35 : 0.08), radius: 10, y: 4)
                VStack(alignment: .leading, spacing: 14) {
                    modePicker.labelsHidden()
                    Divider()
                    accentColorRow
                    Divider()
                    windowBackgroundControls
                }
                .padding(16).background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 12))

                sectionHeader(L("校对字幕")) {
                    Button(L("恢复默认")) { manager.resetProofreading() }
                        .buttonStyle(.borderless).font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 14) {
                    proofreadingControls
                }
                .padding(16).background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 12))

                sectionHeader(L("播放器字幕")) {
                    Button(L("恢复默认")) {
                        manager.resetPlayerSubtitles()
                        draftPlayerOpacity = manager.playerBackgroundOpacity
                    }
                    .buttonStyle(.borderless).font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 14) {
                    playerControls
                }
                .padding(16).background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 12))

                HStack {
                    Text(L("仅重置本设备外观偏好，不影响任务、模型与导出设置。"))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("恢复全部外观默认")) {
                        manager.resetAll()
                        draftWindowOpacity = manager.windowOpacity
                        draftPlayerOpacity = manager.playerBackgroundOpacity
                    }
                    .buttonStyle(.bordered).disabled(manager.wallpaperBusy)
                }
            }
            .frame(maxWidth: 680).padding(24).frame(maxWidth: .infinity)
        }
        .onChange(of: manager.tintOption) { draftWindowOpacity = manager.windowOpacity }
        .fileImporter(isPresented: $choosingWallpaper, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url): Task { await manager.loadWallpaper(importing: url) }
            case .failure(let error): manager.wallpaperError = error.localizedDescription
            }
        }
        .onDisappear { commitPendingSliders() }
        .onAppear { syncDrafts() }
    }

    private func sectionHeader(_ title: String, @ViewBuilder trailing: () -> some View = { EmptyView() }) -> some View {
        HStack {
            Text(title).font(.headline)
            Spacer()
            trailing()
        }
    }
    #endif

    // MARK: - iOS

    #if os(iOS)
    private var iOSBody: some View {
        Form {
            Section {
                modePicker
                accentColorRow

                Button(L("恢复主题默认")) { manager.resetTheme() }
                    .font(.subheadline).foregroundStyle(.secondary)
            } header: { Text(L("主题")) }

            Section {
                proofreadingControls
                Button(L("恢复校对默认")) { manager.resetProofreading() }
                    .font(.subheadline).foregroundStyle(.secondary)
            } header: { Text(L("校对字幕")) }

            Section {
                playerControls
                Button(L("恢复播放器默认")) {
                    manager.resetPlayerSubtitles()
                    draftPlayerOpacity = manager.playerBackgroundOpacity
                }
                .font(.subheadline).foregroundStyle(.secondary)
            } header: { Text(L("播放器字幕")) }

            Section {
                Button(L("恢复全部外观默认"), role: .destructive) {
                    manager.resetAll()
                    draftPlayerOpacity = manager.playerBackgroundOpacity
                }
            } footer: {
                Text(L("仅重置本设备外观偏好，不影响任务、模型与导出设置。"))
            }
        }
        .navigationTitle(L("外观"))
        .onDisappear { commitPendingSliders() }
        .onAppear { syncDrafts() }
    }
    #endif

    // MARK: - Shared Controls

    private var modePicker: some View {
        Picker(L("外观模式"), selection: $manager.mode) {
            Text(L("跟随系统")).tag(AppearanceMode.system)
            Text(L("浅色")).tag(AppearanceMode.light)
            Text(L("深色")).tag(AppearanceMode.dark)
        }
        .pickerStyle(.segmented)
    }

    @ViewBuilder private var proofreadingControls: some View {
        subtitlePreview(player: false)
        presetRow
        optionPicker(L("字幕字体"), selection: $manager.subtitleFont) {
            Text(L("系统默认")).tag(SubtitleFontDesign.standard)
            Text(L("圆体")).tag(SubtitleFontDesign.rounded)
            Text(L("衬线体")).tag(SubtitleFontDesign.serif)
        }
        optionPicker(L("双语译文颜色"), selection: $manager.translationTone) {
            Text(L("琥珀")).tag(TranslationTextTone.amber)
            Text(L("强调色")).tag(TranslationTextTone.accent)
            Text(L("中性")).tag(TranslationTextTone.neutral)
        }
        Text(L("字体和译文颜色也用于播放器，不影响导出。")).font(.caption).foregroundStyle(.secondary)
        fontStepperRow(title: L("原文字号"), value: $manager.sourceFontSize, range: AppearanceManager.sourceFontRange)
        fontStepperRow(title: L("译文字号"), value: $manager.translationFontSize, range: AppearanceManager.translationFontRange)
        optionPicker(L("行距与间距"), selection: $manager.cueDensity) {
            Text(L("紧凑")).tag(CueDensity.compact)
            Text(L("标准")).tag(CueDensity.standard)
            Text(L("宽松")).tag(CueDensity.comfortable)
        }
        optionPicker(L("双语顺序"), selection: $manager.bilingualOrder) {
            Text(L("原文在上")).tag(BilingualOrder.sourceFirst)
            Text(L("译文在上")).tag(BilingualOrder.translationFirst)
        }
        optionPicker(L("当前句高亮"), selection: $manager.activeCueHighlight) {
            Text(L("背景与侧边线")).tag(ActiveCueHighlight.backgroundAndBar)
            Text(L("仅侧边线")).tag(ActiveCueHighlight.barOnly)
            Text(L("文字强调")).tag(ActiveCueHighlight.textEmphasis)
        }
        Toggle(L("淡化已播放字幕"), isOn: $manager.dimPlayedCues)
    }

    @ViewBuilder private var playerControls: some View {
        subtitlePreview(player: true)
        fontStepperRow(title: L("播放器字号"), value: $manager.playerFontSize, range: AppearanceManager.playerFontRange)
        optionPicker(L("字幕背景"), selection: $manager.playerStyle) {
            Text(L("卡片")).tag(PlayerSubtitleStyle.card)
            Text(L("渐变")).tag(PlayerSubtitleStyle.gradient)
        }
        playerOpacityRow
        Picker(L("字幕位置"), selection: $manager.playerPosition) {
            Text(L("底部")).tag(PlayerSubtitlePosition.bottom)
            Text(L("顶部")).tag(PlayerSubtitlePosition.top)
        }
        .pickerStyle(.segmented)
        Toggle(L("双语顺序沿用校对偏好"), isOn: $manager.playerFollowsBilingualOrder)
    }

    private func optionPicker<Value: Hashable, Options: View>(_ title: String, selection: Binding<Value>,
                                                              @ViewBuilder options: () -> Options) -> some View {
        #if os(macOS)
        LabeledContent(title) {
            Picker(title, selection: selection, content: options).labelsHidden().pickerStyle(.segmented)
        }
        #else
        Picker(title, selection: selection, content: options)
        #endif
    }

    private var accentColorRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("强调色"))
            let options = Group {
                ForEach(AccentColorOption.allCases) { option in
                    let isSelected = manager.accentColorOption == option
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                            manager.accentColorOption = option
                        }
                    } label: {
                        VStack(spacing: 4) {
                            ZStack {
                                if option == .system {
                                    Circle().fill(AngularGradient(colors: [.blue, .teal, .orange, .pink, .indigo, .blue], center: .center))
                                        .frame(width: 20, height: 20)
                                } else {
                                    Circle().fill(option.color).frame(width: 20, height: 20)
                                }
                                if isSelected {
                                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                                }
                            }
                            .overlay {
                                if isSelected {
                                    Circle().strokeBorder(option == .system ? Color.primary.opacity(0.6) : option.color, lineWidth: 2)
                                        .frame(width: 26, height: 26)
                                }
                            }
                            .frame(width: 28, height: 28)
                            Text(option.label).font(.caption2).foregroundStyle(isSelected ? .primary : .secondary)
                                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(option.label)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            #if os(iOS)
            let columns = horizontalSizeClass == .compact ? 3 : AccentColorOption.allCases.count
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: columns), spacing: 12) { options }
            #else
            HStack(spacing: 12) { options }
            #endif
        }
    }

    private var presetRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("校对预设"))
                Spacer()
                Text(presetLabel(manager.activePreset)).font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                ForEach(ProofreadingPreset.allCases) { preset in
                    let selected = manager.activePreset == preset
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                            manager.applyPreset(preset)
                        }
                    } label: {
                        Text(presetTitle(preset))
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(selected ? manager.accentColor.opacity(0.16) : Color.secondary.opacity(0.08),
                                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(selected ? manager.accentColor.opacity(0.6) : .clear, lineWidth: 1))
                            .foregroundStyle(selected ? manager.accentColor : .primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private func fontStepperRow(title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text("\(Int(value.wrappedValue.rounded())) pt")
                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            Stepper(title, value: value, in: range, step: 1).labelsHidden()
        }
    }

    private var playerOpacityRow: some View {
        HStack(spacing: 12) {
            Text(L("背景不透明度"))
            Slider(value: Binding(get: { draftPlayerOpacity }, set: { value in
                draftPlayerOpacity = value
                if !isEditingPlayerOpacity { manager.playerBackgroundOpacity = value }
            }), in: AppearanceManager.playerOpacityRange, step: 0.05, onEditingChanged: { editing in
                isEditingPlayerOpacity = editing
                if !editing { manager.playerBackgroundOpacity = draftPlayerOpacity }
            })
            .accessibilityLabel(L("背景不透明度"))
            Text(draftPlayerOpacity.formatted(.percent.precision(.fractionLength(0))))
                .monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 40, alignment: .trailing)
        }
    }

    // MARK: - Live Previews

    private func subtitlePreview(player: Bool) -> some View {
        Group {
            switch Self.samples {
            case .failure(let error): Text(error.localizedDescription).foregroundStyle(.red)
            case .success(let cues):
                if player {
                    ZStack(alignment: manager.playerPosition == .top ? .top : .bottom) {
                        LinearGradient(colors: [Color(red: 0.94, green: 0.84, blue: 0.68), Color(red: 0.38, green: 0.54, blue: 0.64), Color(red: 0.06, green: 0.08, blue: 0.12)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                        PlayerSubtitleOverlayView(cues: [cues[1]], previewKind: .bilingual, backgroundOpacity: draftPlayerOpacity,
                                                  horizontalInset: 12, edgeInset: 10)
                    }
                    .frame(minHeight: 124)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.secondary.opacity(0.22), lineWidth: 1))
                } else {
                    VStack(alignment: .leading, spacing: manager.cueDensity.rowSpacing(readingMode: false)) {
                        ForEach(Array(cues.enumerated()), id: \.element.id) { index, cue in
                            previewCueRow(cue: cue, isPast: index == 0, isActive: index == 1)
                        }
                    }
                    .padding(10)
                    .background(Color.voxlineWindowBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.secondary.opacity(0.22), lineWidth: 1))
                }
            }
        }
        .environment(\.colorScheme, previewColorScheme)
        .tint(manager.tintOverride)
        #if os(iOS)
        .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
        #endif
    }

    private func previewCueRow(cue: SubtitleCue, isPast: Bool, isActive: Bool) -> some View {
        let density = manager.cueDensity
        #if os(macOS)
        let layout = AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        #else
        let layout = AnyLayout(VStackLayout(alignment: .leading, spacing: density.blockSpacing))
        #endif
        return layout {
            CueTimestamp(milliseconds: cue.startMilliseconds, isActive: isActive)
                #if os(macOS)
                .frame(width: 86, alignment: .leading).padding(.top, 2)
                #endif
            VStack(alignment: .leading, spacing: density.blockSpacing) {
                CueLines(cue: cue, isActive: isActive)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10).padding(.vertical, density.verticalPadding(readingMode: false))
        .modifier(CueHighlight(isActive: isActive, isPast: isPast))
    }

    private func presetTitle(_ preset: ProofreadingPreset) -> String {
        switch preset {
        case .standard: L("标准")
        case .compact: L("紧凑校对")
        case .comfortable: L("舒适阅读")
        case .translationFirst: L("译文优先")
        }
    }

    private func presetLabel(_ preset: ProofreadingPreset?) -> String {
        preset.map(presetTitle) ?? L("自定义")
    }

    private func syncDrafts() {
        #if os(macOS)
        draftWindowOpacity = manager.windowOpacity
        #endif
        draftPlayerOpacity = manager.playerBackgroundOpacity
    }

    private func commitPendingSliders() {
        #if os(macOS)
        if isEditingWindowOpacity { manager.windowOpacity = draftWindowOpacity }
        isEditingWindowOpacity = false
        #endif
        if isEditingPlayerOpacity { manager.playerBackgroundOpacity = draftPlayerOpacity }
        isEditingPlayerOpacity = false
    }

    // MARK: - macOS Ambient Preview

    #if os(macOS)
    private var previewMockWindow: some View {
        let isDark = previewColorScheme == .dark
        let sidebarBg = isDark ? Color(red: 0.16, green: 0.17, blue: 0.19) : Color(red: 0.92, green: 0.92, blue: 0.93)
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Circle().fill(Color(red: 1.0, green: 0.38, blue: 0.35)).frame(width: 8, height: 8)
                    Circle().fill(Color(red: 1.0, green: 0.76, blue: 0.20)).frame(width: 8, height: 8)
                    Circle().fill(Color(red: 0.20, green: 0.78, blue: 0.35)).frame(width: 8, height: 8)
                    Spacer()
                }
                .padding(.horizontal, 10).padding(.top, 9).padding(.bottom, 8)
                VStack(alignment: .leading, spacing: 6) {
                    sidebarItem(icon: "tray.full.fill", title: L("全部任务"), active: true, isDark: isDark)
                    sidebarItem(icon: "character.book.closed", title: L("翻译服务"), active: false, isDark: isDark)
                    sidebarItem(icon: "waveform", title: L("云端转写"), active: false, isDark: isDark)
                    Spacer()
                }
                .padding(.horizontal, 8).padding(.bottom, 8)
            }
            .frame(width: 140).background(sidebarBg)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.20)).frame(width: 60, height: 8)
                    Spacer()
                    RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.15)).frame(width: 24, height: 8)
                }
                .padding(.horizontal, 12).padding(.top, 9).padding(.bottom, 7)
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.20)).frame(width: 80, height: 10)
                        Spacer()
                        RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.15)).frame(width: 32, height: 10)
                    }
                    HStack(spacing: 10) {
                        IconBadge(systemName: "waveform", tint: .secondary, size: 28, cornerRadius: 6)
                        VStack(alignment: .leading, spacing: 4) {
                            RoundedRectangle(cornerRadius: 3).fill((isDark ? Color.white : Color.black).opacity(0.70)).frame(width: 120, height: 8)
                            RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.35)).frame(width: 70, height: 6)
                        }
                        Spacer()
                        Circle().fill(.green).frame(width: 6, height: 6)
                    }
                    .padding(10).nativeControlSurface(cornerRadius: 8)
                    RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.25)).frame(width: 160, height: 6).padding(.horizontal, 4)
                    Spacer()
                }
                .padding(12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { MainWindowAmbientBackground(opacity: draftWindowOpacity) }
        }
        .environment(\.colorScheme, previewColorScheme)
    }

    private func sidebarItem(icon: String, title: String, active: Bool, isDark: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 10))
            Text(title).font(.system(size: 11, weight: active ? .medium : .regular))
            Spacer()
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background { if active { RoundedRectangle(cornerRadius: 6, style: .continuous).fill(manager.accentColor.opacity(isDark ? 0.25 : 0.15)) } }
        .foregroundStyle(active ? manager.accentColor : Color.secondary)
    }

    private var windowBackgroundControls: some View {
        let custom = manager.tintOption == .customImage
        let label = custom ? L("图片不透明度") : L("主题色浓度")
        return VStack(alignment: .leading, spacing: 12) {
            optionPicker(L("窗口背景"), selection: Binding(get: { manager.tintOption }, set: { option in
                if option == .customImage && !manager.hasWallpaperFile {
                    choosingWallpaper = true
                } else {
                    manager.tintOption = option
                }
            })) {
                Text(L("无")).tag(TintOption.none)
                Text(L("冰川天青")).tag(TintOption.appIcon)
                Text(L("跟随强调色")).tag(TintOption.accent)
                Text(L("自定义图片")).tag(TintOption.customImage)
            }
            if custom {
                HStack {
                    Button(L("更换图片…")) { choosingWallpaper = true }
                    Button(L("移除图片"), role: .destructive) { manager.removeWallpaper() }
                    if manager.wallpaperBusy { ProgressView().controlSize(.small) }
                    Spacer()
                    Toggle(L("柔化背景"), isOn: Binding(get: { manager.wallpaperSoftened }, set: { value in
                        Task { await manager.loadWallpaper(soften: value) }
                    })).disabled(manager.wallpaper == nil)
                }
                Text(L("图片仅保存在本机。恢复默认会保留图片。")).font(.caption).foregroundStyle(.secondary)
            }
            if manager.tintOption != .none {
                HStack {
                    Text(label)
                    Slider(value: Binding(get: { draftWindowOpacity }, set: { value in
                        draftWindowOpacity = value
                        if !isEditingWindowOpacity { manager.windowOpacity = value }
                    }), in: custom ? AppearanceManager.wallpaperRange : 0...0.08,
                       step: custom ? 0.01 : 0.005, onEditingChanged: { editing in
                        isEditingWindowOpacity = editing
                        if !editing { manager.windowOpacity = draftWindowOpacity }
                    })
                    .accessibilityLabel(label)
                    Text(draftWindowOpacity.formatted(.percent.precision(.fractionLength(0...1))))
                        .monospacedDigit().frame(width: 48, alignment: .trailing)
                }
                if reduceTransparency {
                    Text(L("已开启“降低透明度”，窗口使用纯色背景。")).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error = manager.wallpaperError {
                InlineBanner(error, tone: .error)
            }
        }
        .disabled(manager.wallpaperBusy)
    }
    #endif
}
