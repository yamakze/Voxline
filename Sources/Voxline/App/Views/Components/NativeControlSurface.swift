import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

#if os(macOS)
extension View {
    func workspacePageInsets() -> some View {
        padding(.horizontal, 28).padding(.vertical, 24).frame(maxWidth: .infinity)
    }
}

struct WorkspaceListSurface: ViewModifier {
    static let maxWidth: CGFloat = 880
    var previewOpacity: Double?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    @MainActor
    static func hasWallpaper(opacity: Double? = nil) -> Bool {
        AppearanceManager.shared.wallpaper != nil && (opacity ?? AppearanceManager.shared.wallpaperOpacity) > 0
    }

    static func wallpaperVeil(for scheme: ColorScheme, emphasis: Bool = false) -> Color {
        let base = scheme == .dark ? Color.black : .white
        if emphasis {
            return base.opacity(scheme == .dark ? 0.28 : 0.38)
        }
        return base.opacity(scheme == .dark ? 0.18 : 0.24)
    }

    func body(content: Content) -> some View {
        let hasImage = Self.hasWallpaper(opacity: previewOpacity)
        content
            .padding(4)
            .background {
                let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
                if reduceTransparency {
                    shape.fill(Color.voxlineControlBackground)
                } else if hasImage {
                    // Keep the picture in focus underneath the text.
                    shape.fill(Self.wallpaperVeil(for: scheme))
                } else {
                    shape.fill(Color.voxlineControlBackground.opacity(0.72))
                }
            }
            .frame(maxWidth: Self.maxWidth)
    }
}
#endif

public struct NativeControlSurface: ViewModifier {
    var cornerRadius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    public init(cornerRadius: CGFloat = 14) { self.cornerRadius = cornerRadius }

    @ViewBuilder public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        #if os(macOS)
        if reduceTransparency {
            content
                .background(Color.voxlineControlBackground, in: shape)
                .overlay(shape.strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1))
        } else {
            content
                .background(shape.fill(.regularMaterial))
                .overlay(shape.strokeBorder(colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.06), lineWidth: 1))
        }
        #else
        if reduceTransparency {
            content.background(Color.voxlineControlBackground, in: shape)
        } else if #available(iOS 26, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
        #endif
    }
}

public struct NativeSubtitleOverlaySurface: ViewModifier {
    var backgroundOpacity: Double
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    public init(backgroundOpacity: Double = 0.55) { self.backgroundOpacity = backgroundOpacity }

    @ViewBuilder public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let clamped = min(max(backgroundOpacity, 0), 1)
        if reduceTransparency {
            content
                .background(Color.black.opacity(max(clamped, 0.85)), in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.3), lineWidth: 1))
        } else if clamped <= 0.001 {
            content
        } else {
            #if os(iOS)
            if #available(iOS 26, *) {
                content
                    .glassEffect(.regular, in: shape)
                    .background(Color.black.opacity(clamped * 0.85), in: shape)
                    .overlay(shape.strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
            } else {
                content
                    .background(.ultraThinMaterial, in: shape)
                    .background(Color.black.opacity(clamped), in: shape)
                    .overlay(shape.strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
            }
            #else
            content
                .background { ZStack { shape.fill(.ultraThinMaterial); shape.fill(Color.black.opacity(clamped)) } }
                .overlay(shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
            #endif
        }
    }
}

public extension View {
    func nativeControlSurface(cornerRadius: CGFloat = 14) -> some View { modifier(NativeControlSurface(cornerRadius: cornerRadius)) }
    func subtitleOverlaySurface(backgroundOpacity: Double = 0.55) -> some View {
        modifier(NativeSubtitleOverlaySurface(backgroundOpacity: backgroundOpacity))
    }
}

extension Color {
    static var voxlineControlBackground: Color {
        #if os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(uiColor: .secondarySystemGroupedBackground)
        #endif
    }

    static var voxlineWindowBackground: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemGroupedBackground)
        #endif
    }

    static var voxlineTextBackground: Color {
        #if os(macOS)
        Color(nsColor: .textBackgroundColor)
        #else
        Color(uiColor: .secondarySystemBackground)
        #endif
    }
}
