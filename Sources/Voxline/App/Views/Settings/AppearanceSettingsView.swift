import SwiftUI
import VoxlineCore

public struct AppearanceSettingsView: View {
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var manager = AppearanceManager.shared
    #if os(macOS)
    @State private var draftTintOpacity: Double
    @State private var isEditingTintOpacity = false
    #endif
    @State private var draftPlayerOpacity: Double
    @State private var isEditingPlayerOpacity = false

    public init() {
        #if os(macOS)
        _draftTintOpacity = State(initialValue: AppearanceManager.shared.tintOpacity)
        #endif
        _draftPlayerOpacity = State(initialValue: AppearanceManager.shared.playerBackgroundOpacity)
    }

    private var previewColorScheme: ColorScheme { manager.mode.colorScheme ?? systemColorScheme }

    private static let previewCueIDs = [UUID(), UUID(), UUID()]

    private var previewCues: [SubtitleCue] {
        let items: [(Int64, Int64, String, String)] = [
            (12_000, 15_500,
             L("欢迎收听本期节目，今天我们聊聊语音转写与字幕校对。"),
             "Welcome to this episode on speech transcription and proofreading."),
            (16_000, 20_500,
             L("清晰的字号与高亮层级能减轻长时间校对的视觉疲劳。"),
             "Clear font sizing and active highlights ease long proofreading sessions."),
            (21_000, 24_800,
             L("所有外观偏好仅保存在当前设备，不影响字幕导出结果。"),
             "Appearance preferences stay on this device and never alter exports.")
        ]
        return zip(Self.previewCueIDs, items).compactMap { id, item in
            guard var cue = try? SubtitleCue(id: id, startMilliseconds: item.0, endMilliseconds: item.1, sourceText: item.2) else {
                return nil
            }
            cue.translation = .succeeded(text: item.3, sourceRevision: 1)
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
                sectionHeader(L("预览"))
                previewMockWindow
                    .frame(height: 156).clipShape(.rect(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1))
                    .shadow(color: .black.opacity(previewColorScheme == .dark ? 0.35 : 0.08), radius: 10, y: 4)

                liveSubtitlePreviews
                    .environment(\.colorScheme, previewColorScheme)
                    .tint(manager.tintOverride)

                sectionHeader(L("主题")) {
                    Button(L("恢复默认")) {
                        manager.resetTheme()
                        draftTintOpacity = manager.tintOpacity
                    }
                    .buttonStyle(.borderless).font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 14) {
                    Picker(L("外观模式"), selection: $manager.mode) {
                        Text(L("跟随系统")).tag(AppearanceMode.system)
                        Text(L("浅色")).tag(AppearanceMode.light)
                        Text(L("深色")).tag(AppearanceMode.dark)
                    }
                    .pickerStyle(.segmented).labelsHidden()

                    Divider()
                    accentColorRow
                    Divider()
                    HStack {
                        Text(L("微染主题色"))
                        Spacer()
                        HStack(spacing: 16) {
                            tintSwatch(option: .appIcon, label: L("默认"))
                            tintSwatch(option: .none, label: L("无"))
                        }
                    }
                    Divider()
                    HStack {
                        Text(L("主题色浓度")).foregroundStyle(manager.tintOption == .none ? .secondary : .primary)
                        Slider(value: Binding(get: { draftTintOpacity }, set: { value in
                            draftTintOpacity = value
                            if !isEditingTintOpacity { manager.tintOpacity = value }
                        }), in: 0...0.08, step: 0.005, onEditingChanged: { editing in
                            isEditingTintOpacity = editing
                            if !editing { manager.tintOpacity = draftTintOpacity }
                        })
                        .accessibilityLabel(L("主题色浓度")).disabled(manager.tintOption == .none)
                        Text((manager.tintOption == .none ? 0 : draftTintOpacity).formatted(.percent.precision(.fractionLength(0...1))))
                            .monospacedDigit().foregroundStyle(manager.tintOption == .none ? .tertiary : .primary)
                            .frame(width: 40, alignment: .trailing)
                    }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: manager.tintOption)
                }
                .padding(16).background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 12))

                sectionHeader(L("校对字幕")) {
                    Button(L("恢复默认")) { manager.resetProofreading() }
                        .buttonStyle(.borderless).font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 14) {
                    presetRow
                    Divider()
                    fontStepperRow(title: L("原文字号"), value: $manager.sourceFontSize, range: AppearanceManager.sourceFontRange)
                    Divider()
                    fontStepperRow(title: L("译文字号"), value: $manager.translationFontSize, range: AppearanceManager.translationFontRange)
                    Divider()
                    HStack {
                        Text(L("行距与间距"))
                        Spacer()
                        Picker(L("行距与间距"), selection: $manager.cueDensity) {
                            Text(L("紧凑")).tag(CueDensity.compact)
                            Text(L("标准")).tag(CueDensity.standard)
                            Text(L("宽松")).tag(CueDensity.comfortable)
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 210)
                    }
                    Divider()
                    HStack {
                        Text(L("双语顺序"))
                        Spacer()
                        Picker(L("双语顺序"), selection: $manager.bilingualOrder) {
                            Text(L("原文在上")).tag(BilingualOrder.sourceFirst)
                            Text(L("译文在上")).tag(BilingualOrder.translationFirst)
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 210)
                    }
                    Divider()
                    HStack {
                        Text(L("当前句高亮"))
                        Spacer()
                        Picker(L("当前句高亮"), selection: $manager.activeCueHighlight) {
                            Text(L("背景与侧边线")).tag(ActiveCueHighlight.backgroundAndBar)
                            Text(L("仅侧边线")).tag(ActiveCueHighlight.barOnly)
                            Text(L("文字强调")).tag(ActiveCueHighlight.textEmphasis)
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 260)
                    }
                    Divider()
                    Toggle(L("淡化已播放字幕"), isOn: $manager.dimPlayedCues)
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
                    fontStepperRow(title: L("播放器字号"), value: $manager.playerFontSize, range: AppearanceManager.playerFontRange)
                    Divider()
                    playerOpacityRow
                    Divider()
                    HStack {
                        Text(L("字幕位置"))
                        Spacer()
                        Picker(L("字幕位置"), selection: $manager.playerPosition) {
                            Text(L("底部")).tag(PlayerSubtitlePosition.bottom)
                            Text(L("顶部")).tag(PlayerSubtitlePosition.top)
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 180)
                    }
                    Divider()
                    Toggle(L("双语顺序沿用校对偏好"), isOn: $manager.playerFollowsBilingualOrder)
                }
                .padding(16).background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 12))

                HStack {
                    Text(L("仅重置本设备外观偏好，不影响任务、模型与导出设置。"))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("恢复全部外观默认")) {
                        manager.resetAll()
                        draftTintOpacity = manager.tintOpacity
                        draftPlayerOpacity = manager.playerBackgroundOpacity
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(24)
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
            Section(L("实时预览")) {
                liveSubtitlePreviews
                    .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                    .environment(\.colorScheme, previewColorScheme)
                    .tint(manager.tintOverride)
            }

            Section {
                Picker(L("外观模式"), selection: $manager.mode) {
                    Text(L("跟随系统")).tag(AppearanceMode.system)
                    Text(L("浅色")).tag(AppearanceMode.light)
                    Text(L("深色")).tag(AppearanceMode.dark)
                }
                .pickerStyle(.segmented)

                accentColorRow

                Button(L("恢复主题默认")) { manager.resetTheme() }
                    .font(.subheadline).foregroundStyle(.secondary)
            } header: { Text(L("主题")) }

            Section {
                presetRow
                fontStepperRow(title: L("原文字号"), value: $manager.sourceFontSize, range: AppearanceManager.sourceFontRange)
                fontStepperRow(title: L("译文字号"), value: $manager.translationFontSize, range: AppearanceManager.translationFontRange)
                Picker(L("行距与间距"), selection: $manager.cueDensity) {
                    Text(L("紧凑")).tag(CueDensity.compact)
                    Text(L("标准")).tag(CueDensity.standard)
                    Text(L("宽松")).tag(CueDensity.comfortable)
                }
                Picker(L("双语顺序"), selection: $manager.bilingualOrder) {
                    Text(L("原文在上")).tag(BilingualOrder.sourceFirst)
                    Text(L("译文在上")).tag(BilingualOrder.translationFirst)
                }
                Picker(L("当前句高亮"), selection: $manager.activeCueHighlight) {
                    Text(L("背景与侧边线")).tag(ActiveCueHighlight.backgroundAndBar)
                    Text(L("仅侧边线")).tag(ActiveCueHighlight.barOnly)
                    Text(L("文字强调")).tag(ActiveCueHighlight.textEmphasis)
                }
                Toggle(L("淡化已播放字幕"), isOn: $manager.dimPlayedCues)
                Button(L("恢复校对默认")) { manager.resetProofreading() }
                    .font(.subheadline).foregroundStyle(.secondary)
            } header: { Text(L("校对字幕")) }

            Section {
                fontStepperRow(title: L("播放器字号"), value: $manager.playerFontSize, range: AppearanceManager.playerFontRange)
                playerOpacityRow
                Picker(L("字幕位置"), selection: $manager.playerPosition) {
                    Text(L("底部")).tag(PlayerSubtitlePosition.bottom)
                    Text(L("顶部")).tag(PlayerSubtitlePosition.top)
                }
                .pickerStyle(.segmented)
                Toggle(L("双语顺序沿用校对偏好"), isOn: $manager.playerFollowsBilingualOrder)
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

    private var accentColorRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("强调色"))
            HStack(spacing: 12) {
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
                            Text(option.label).font(.caption2).foregroundStyle(isSelected ? .primary : .secondary).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(option.label)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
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

    private var liveSubtitlePreviews: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: manager.cueDensity.rowSpacing(readingMode: false)) {
                ForEach(Array(previewCues.enumerated()), id: \.element.id) { index, cue in
                    previewCueRow(cue: cue, isPast: index == 0, isActive: index == 1)
                }
            }
            .padding(10)
            .background(Color.voxlineWindowBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.secondary.opacity(0.22), lineWidth: 1))

            ZStack(alignment: manager.playerPosition == .top ? .top : .bottom) {
                LinearGradient(colors: [Color(red: 0.12, green: 0.16, blue: 0.24), Color(red: 0.06, green: 0.08, blue: 0.12)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                PlayerSubtitleOverlayView(
                    cues: [previewCues[1]],
                    previewKind: .bilingual,
                    fontSize: manager.playerFontSize,
                    backgroundOpacity: draftPlayerOpacity,
                    bilingualOrder: manager.effectivePlayerBilingualOrder
                )
                .padding(.horizontal, 12)
                .padding(manager.playerPosition == .top ? .top : .bottom, 10)
            }
            .frame(height: 124)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.secondary.opacity(0.22), lineWidth: 1))
        }
    }

    private func previewCueRow(cue: SubtitleCue, isPast: Bool, isActive: Bool) -> some View {
        let density = manager.cueDensity
        let highlight = manager.activeCueHighlight
        let accent = manager.accentColor
        let timestamp = String(format: "00:%02lld.000", cue.startMilliseconds / 1000)
        return HStack(alignment: .top, spacing: 10) {
            HStack(spacing: 4) {
                if isActive && highlight == .textEmphasis {
                    Image(systemName: "play.fill").font(.system(size: 8))
                }
                Text(timestamp).font(.system(size: 11, weight: isActive ? .semibold : .medium, design: .monospaced))
            }
            .foregroundStyle(isActive ? accent : .secondary)
            .frame(width: 72, alignment: .leading).padding(.top, 2)

            VStack(alignment: .leading, spacing: density.blockSpacing) {
                if manager.bilingualOrder == .translationFirst {
                    previewTranslationLine(cue: cue, isActive: isActive)
                    previewSourceLine(cue: cue, isActive: isActive)
                } else {
                    previewSourceLine(cue: cue, isActive: isActive)
                    previewTranslationLine(cue: cue, isActive: isActive)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10).padding(.vertical, density.verticalPadding(readingMode: false))
        .background {
            if isActive && highlight == .backgroundAndBar {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(accent.opacity(0.12))
            }
        }
        .overlay {
            if isActive && highlight == .textEmphasis {
                RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(accent.opacity(0.35), lineWidth: 1)
            }
        }
        .overlay(alignment: .leading) {
            if isActive && (highlight == .backgroundAndBar || highlight == .barOnly) {
                Capsule().fill(accent).frame(width: highlight == .barOnly ? 4 : 3.5).padding(.vertical, 5).padding(.leading, 3)
            }
        }
        .opacity(manager.dimPlayedCues && isPast && !isActive ? 0.8 : 1)
    }

    private func previewSourceLine(cue: SubtitleCue, isActive: Bool) -> some View {
        let emphasized = isActive && manager.activeCueHighlight == .textEmphasis
        return Text(cue.sourceText)
            .font(.system(size: manager.effectiveSourceFontSize(readingMode: false), weight: isActive ? .semibold : .medium))
            .foregroundStyle(emphasized ? manager.accentColor : .primary)
            .lineSpacing(manager.cueDensity.sourceLineSpacing)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func previewTranslationLine(cue: SubtitleCue, isActive: Bool) -> some View {
        if case .succeeded(let text, _) = cue.translation {
            Text(text)
                .font(.system(size: manager.effectiveTranslationFontSize(readingMode: false), weight: isActive ? .semibold : .regular))
                .foregroundStyle(Color.voxlineTranslationText)
                .lineSpacing(manager.cueDensity.translationLineSpacing)
                .fixedSize(horizontal: false, vertical: true)
        }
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
        draftTintOpacity = manager.tintOpacity
        #endif
        draftPlayerOpacity = manager.playerBackgroundOpacity
    }

    private func commitPendingSliders() {
        #if os(macOS)
        if isEditingTintOpacity { manager.tintOpacity = draftTintOpacity }
        isEditingTintOpacity = false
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
                        IconBadge(systemName: "waveform", tint: manager.tintOption == .appIcon ? .voxlineGlacierAzure : .secondary, size: 28, cornerRadius: 6)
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
            .background { MainWindowAmbientBackground(opacity: draftTintOpacity) }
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

    private func tintSwatch(option: TintOption, label: String) -> some View {
        let isSelected = manager.tintOption == option
        return Button { withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { manager.tintOption = option } } label: {
            HStack(spacing: 6) {
                ZStack {
                    if option == .appIcon {
                        Circle().fill(LinearGradient(colors: [Color(red: 0.22, green: 0.74, blue: 0.97), Color(red: 0.055, green: 0.647, blue: 0.914)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 18, height: 18)
                    } else {
                        Circle().strokeBorder(Color.secondary.opacity(0.40), lineWidth: 1.5)
                            .background(Circle().fill(Color.secondary.opacity(0.12))).frame(width: 18, height: 18)
                            .overlay { Rectangle().fill(Color.secondary.opacity(0.55)).frame(width: 1.5, height: 10).rotationEffect(.degrees(45)) }
                    }
                }
                .overlay {
                    if isSelected {
                        Circle().strokeBorder(option == .appIcon ? Color.voxlineGlacierAzure : Color.primary.opacity(0.50), lineWidth: 2).frame(width: 24, height: 24)
                    }
                }
                .frame(width: 26, height: 26)
                Text(label).font(.subheadline).foregroundStyle(isSelected ? .primary : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(isSelected ? .isSelected : [])
    }
    #endif
}
