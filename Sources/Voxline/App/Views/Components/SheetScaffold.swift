import SwiftUI

func L(_ value: String.LocalizationValue) -> String {
    String(localized: value, bundle: appLocalizationBundle)
}

/// Shared modal sheet chrome unifying macOS header/footer bars and iOS navigation toolbars.
struct ModalSheetScaffold<HeaderExtra: View, Content: View, FooterLeading: View, FooterTrailing: View>: View {
    let title: String
    let subtitle: String?
    let icon: String?
    let width: CGFloat
    let minHeight: CGFloat?
    let maxHeight: CGFloat?
    @ViewBuilder let headerExtra: () -> HeaderExtra
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footerLeading: () -> FooterLeading
    @ViewBuilder let footerTrailing: () -> FooterTrailing

    init(
        title: String,
        subtitle: String? = nil,
        icon: String? = nil,
        width: CGFloat = 480,
        minHeight: CGFloat? = nil,
        maxHeight: CGFloat? = nil,
        @ViewBuilder headerExtra: @escaping () -> HeaderExtra = { EmptyView() },
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder footerLeading: @escaping () -> FooterLeading = { EmptyView() },
        @ViewBuilder footerTrailing: @escaping () -> FooterTrailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.width = width
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.headerExtra = headerExtra
        self.content = content
        self.footerLeading = footerLeading
        self.footerTrailing = footerTrailing
    }

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if let icon {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.voxlineAccent.opacity(0.12))
                        Image(systemName: icon).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.voxlineAccent)
                    }
                    .frame(width: 24, height: 24)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 8)
                headerExtra()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background { Color(nsColor: .windowBackgroundColor).opacity(0.7).background(.regularMaterial) }
            .overlay(alignment: .bottom) { Rectangle().fill(Color(nsColor: .separatorColor).opacity(0.4)).frame(height: 1) }

            content()

            HStack(spacing: 10) {
                footerLeading()
                Spacer()
                footerTrailing()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background { Color(nsColor: .windowBackgroundColor).opacity(0.7).background(.regularMaterial) }
            .overlay(alignment: .top) { Rectangle().fill(Color(nsColor: .separatorColor).opacity(0.4)).frame(height: 1) }
        }
        .frame(width: width)
        .frame(minHeight: minHeight, maxHeight: maxHeight)
        #else
        NavigationStack {
            content()
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { footerLeading() }
                    ToolbarItem(placement: .confirmationAction) { footerTrailing() }
                }
        }
        #endif
    }
}

/// Reusable inline notice/error/warning banner.
struct InlineBanner: View {
    enum Tone {
        case error, warning, info, accent
        var color: Color {
            switch self { case .error: .red; case .warning: .orange; case .info: .secondary; case .accent: .accentColor }
        }
        var defaultIcon: String {
            switch self {
            case .error: "exclamationmark.triangle.fill"
            case .warning: "exclamationmark.triangle.fill"
            case .info: "info.circle"
            case .accent: "info.circle.fill"
            }
        }
    }

    let message: String
    let tone: Tone
    let icon: String?

    init(_ message: String, tone: Tone = .error, icon: String? = nil) {
        self.message = message
        self.tone = tone
        self.icon = icon
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon ?? tone.defaultIcon)
                .foregroundStyle(tone.color)
                .font(.subheadline)
            Text(message)
                .font(.caption)
                .foregroundStyle(tone == .info ? .secondary : tone.color)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(tone.color.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct BorderedTextEditor: View {
    @Binding var text: String
    var minHeight: CGFloat = 84
    var font: Font = .body

    var body: some View {
        TextEditor(text: $text)
            .font(font)
            .frame(minHeight: minHeight)
            .padding(6)
            .background(Color.voxlineTextBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.secondary.opacity(0.24), lineWidth: 1))
    }
}

struct SecondsInputRow: View {
    let label: String
    @Binding var text: String
    var hint: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                TextField("0.000", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 110)
                Text(L("秒")).font(.caption).foregroundStyle(.secondary)
            }
            if let hint {
                Text(hint).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

struct DisclosureToggleRow: View {
    let title: String
    @Binding var isExpanded: Bool

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) { isExpanded.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 12)
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct HoverSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    @State private var isHovered = false
    func body(content: Content) -> some View {
        content
            .background(isHovered ? Color.primary.opacity(0.04) : .clear, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .onHover { isHovered = $0 }
    }
}

extension View {
    func hoverSurface(cornerRadius: CGFloat = 8) -> some View {
        modifier(HoverSurfaceModifier(cornerRadius: cornerRadius))
    }

    func errorAlert(_ title: String, message: Binding<String?>) -> some View {
        alert(title, isPresented: Binding(get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } })) {
            Button(L("好"), role: .cancel) { message.wrappedValue = nil }
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}
