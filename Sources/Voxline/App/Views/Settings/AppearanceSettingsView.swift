#if os(macOS)
import SwiftUI

public struct AppearanceSettingsView: View {
    @Environment(\.colorScheme) private var systemColorScheme
    @State private var manager = AppearanceManager.shared
    @State private var draftTintOpacity: Double
    @State private var isEditingTintOpacity = false

    public init() { _draftTintOpacity = State(initialValue: AppearanceManager.shared.tintOpacity) }

    private var previewColorScheme: ColorScheme { manager.mode.colorScheme ?? systemColorScheme }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(L("预览")).font(.headline)
                previewMockWindow
                    .frame(height: 170).clipShape(.rect(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1))
                    .shadow(color: .black.opacity(previewColorScheme == .dark ? 0.35 : 0.08), radius: 10, y: 4)

                Text(L("外观模式")).font(.headline)
                Picker(L("外观模式"), selection: $manager.mode) {
                    Text(L("跟随系统")).tag(AppearanceMode.system)
                    Text(L("浅色")).tag(AppearanceMode.light)
                    Text(L("深色")).tag(AppearanceMode.dark)
                }
                .pickerStyle(.segmented).labelsHidden()

                Text(L("细节")).font(.headline)
                VStack(spacing: 16) {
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
                            .frame(width: 36, alignment: .trailing)
                    }
                    .animation(.easeInOut(duration: 0.2), value: manager.tintOption)
                }
                .padding(16).background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 12))
            }
            .padding(24)
        }
        .onDisappear { if isEditingTintOpacity { manager.tintOpacity = draftTintOpacity }; isEditingTintOpacity = false }
        .onAppear { draftTintOpacity = manager.tintOpacity }
    }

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
        .background { if active { RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.voxlineAccent.opacity(isDark ? 0.25 : 0.15)) } }
        .foregroundStyle(active ? Color.voxlineAccent : Color.secondary)
    }

    private func tintSwatch(option: TintOption, label: String) -> some View {
        let isSelected = manager.tintOption == option
        return Button { withAnimation(.easeInOut(duration: 0.18)) { manager.tintOption = option } } label: {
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
}
#endif
