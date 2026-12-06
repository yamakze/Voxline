import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

public extension Color {
    static let voxlineAccent = Color.accentColor
    static let voxlineActiveCueBackground = Color.accentColor.opacity(0.12)
    static let voxlineActiveCueBorder = Color.accentColor.opacity(0.25)

    static let voxlineTranslationText: Color = {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(red: 0.98, green: 0.74, blue: 0.32, alpha: 1.0)
                : NSColor(red: 0.64, green: 0.34, blue: 0.04, alpha: 1.0)
        })
        #else
        Color(uiColor: UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(red: 0.98, green: 0.74, blue: 0.32, alpha: 1.0)
                : UIColor(red: 0.64, green: 0.34, blue: 0.04, alpha: 1.0)
        })
        #endif
    }()

    #if os(macOS)
    static let voxlineGlacierAzure = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 1.0)
            : NSColor(red: 0.055, green: 0.647, blue: 0.914, alpha: 1.0)
    })
    #endif
}

#if os(macOS)
public enum AppearanceMode: Int, CaseIterable, Identifiable {
    case system = 0, light = 1, dark = 2
    public var id: Int { rawValue }
    public var colorScheme: ColorScheme? {
        switch self { case .system: nil; case .light: .light; case .dark: .dark }
    }
}

public enum TintOption: String, CaseIterable, Identifiable {
    case appIcon = "appIcon", none = "none"
    public var id: String { rawValue }
}

@Observable @MainActor
public final class AppearanceManager {
    public static let shared = AppearanceManager()
    private static let modeKey = "voxline.appearance.mode"
    private static let tintOptionKey = "voxline.appearance.tintOption"
    private static let tintOpacityKey = "voxline.appearance.tintOpacity"

    public var mode: AppearanceMode { didSet { UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey) } }
    public var tintOption: TintOption { didSet { UserDefaults.standard.set(tintOption.rawValue, forKey: Self.tintOptionKey) } }
    public var tintOpacity: Double { didSet { UserDefaults.standard.set(tintOpacity, forKey: Self.tintOpacityKey) } }

    private init() {
        mode = AppearanceMode(rawValue: UserDefaults.standard.integer(forKey: Self.modeKey)) ?? .system
        tintOption = UserDefaults.standard.string(forKey: Self.tintOptionKey) == TintOption.none.rawValue ? .none : .appIcon
        tintOpacity = (UserDefaults.standard.object(forKey: Self.tintOpacityKey) as? Double) ?? 0.05
    }

    public func resolvedTintColor(opacity: Double? = nil) -> Color? {
        guard tintOption == .appIcon else { return nil }
        let concentration = opacity ?? tintOpacity
        return concentration > 0 ? Color.voxlineGlacierAzure.opacity(concentration) : nil
    }
}

public struct MainWindowAmbientBackground: View {
    public var opacity: Double?
    private var manager = AppearanceManager.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(opacity: Double? = nil) { self.opacity = opacity }

    public var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            if !reduceTransparency, let tint = manager.resolvedTintColor(opacity: opacity) {
                LinearGradient(colors: [tint, tint.opacity(0.35)], startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(colors: [tint.opacity(0.75), .clear], center: .topTrailing, startRadius: 0, endRadius: 680)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

public struct VoxlineMicroTintBackgroundModifier: ViewModifier {
    public init() {}
    public func body(content: Content) -> some View {
        content.background { MainWindowAmbientBackground().ignoresSafeArea() }
    }
}

public extension View {
    func voxlineMicroTintBackground() -> some View { modifier(VoxlineMicroTintBackgroundModifier()) }
}

@MainActor
public final class VoxlineIconManager {
    public static let shared = VoxlineIconManager()
    private let appIcon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap(NSImage.init(contentsOf:))
    private init() {}

    public func ensureDockIconIsSet() {
        if let appIcon { NSApplication.shared.applicationIconImage = appIcon }
    }
    public func loadAppIcon() -> NSImage? { appIcon }
}
#endif
