import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

public extension Color {
    @MainActor static var voxlineAccent: Color { AppearanceManager.shared.accentColor }
    @MainActor static var voxlineActiveCueBackground: Color { AppearanceManager.shared.accentColor.opacity(0.12) }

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

public enum AppearanceMode: Int, CaseIterable, Identifiable, Sendable {
    case system = 0, light = 1, dark = 2
    public var id: Int { rawValue }
    public var colorScheme: ColorScheme? {
        switch self { case .system: nil; case .light: .light; case .dark: .dark }
    }
}

public enum AccentColorOption: String, CaseIterable, Identifiable, Sendable {
    case system, blue, teal, indigo, orange, pink
    public var id: String { rawValue }

    public var color: Color {
        switch self {
        case .system: .accentColor
        case .blue: .blue
        case .teal: .teal
        case .indigo: .indigo
        case .orange: .orange
        case .pink: .pink
        }
    }

    public var tintOverride: Color? { self == .system ? nil : color }

    public var label: String {
        switch self {
        case .system: L("系统默认")
        case .blue: L("海蓝")
        case .teal: L("青碧")
        case .indigo: L("靛青")
        case .orange: L("琥珀")
        case .pink: L("珊瑚")
        }
    }
}

public enum BilingualOrder: String, CaseIterable, Identifiable, Sendable {
    case sourceFirst, translationFirst
    public var id: String { rawValue }
}

public enum CueDensity: String, CaseIterable, Identifiable, Sendable {
    case compact, standard, comfortable
    public var id: String { rawValue }

    public var sourceLineSpacing: CGFloat {
        switch self { case .compact: 2; case .standard: 3; case .comfortable: 5 }
    }

    public var translationLineSpacing: CGFloat {
        switch self { case .compact: 1; case .standard: 2; case .comfortable: 4 }
    }

    public var blockSpacing: CGFloat {
        switch self { case .compact: 4; case .standard: 6; case .comfortable: 8 }
    }

    public func rowSpacing(readingMode: Bool) -> CGFloat {
        let base: CGFloat = switch self { case .compact: 2; case .standard: 4; case .comfortable: 8 }
        return readingMode ? base + 4 : base
    }

    public func verticalPadding(readingMode: Bool) -> CGFloat {
        #if os(macOS)
        let base: CGFloat = switch self { case .compact: 3; case .standard: 5; case .comfortable: 9 }
        return readingMode ? base + 5 : base
        #else
        switch self { case .compact: 6; case .standard: 10; case .comfortable: 14 }
        #endif
    }
}

public enum ActiveCueHighlight: String, CaseIterable, Identifiable, Sendable {
    case backgroundAndBar, barOnly, textEmphasis
    public var id: String { rawValue }
}

enum SubtitleFontDesign: String {
    case standard, rounded, serif

    var design: Font.Design {
        switch self {
        case .standard: .default
        case .rounded: .rounded
        case .serif: .serif
        }
    }
}

enum TranslationTextTone: String {
    case amber, accent, neutral
}

enum PlayerSubtitleStyle: String {
    case card, gradient
}

public enum PlayerSubtitlePosition: String, CaseIterable, Identifiable, Sendable {
    case bottom, top
    public var id: String { rawValue }
}

public enum ProofreadingPreset: String, CaseIterable, Identifiable, Sendable {
    case standard, compact, comfortable, translationFirst
    public var id: String { rawValue }

    public var sourceFontSize: Double {
        switch self { case .standard: 16; case .compact: 15; case .comfortable: 19; case .translationFirst: 14 }
    }

    public var translationFontSize: Double {
        switch self { case .standard: 14; case .compact: 13; case .comfortable: 17; case .translationFirst: 16 }
    }

    public var density: CueDensity {
        switch self { case .standard, .translationFirst: .standard; case .compact: .compact; case .comfortable: .comfortable }
    }

    public var bilingualOrder: BilingualOrder {
        self == .translationFirst ? .translationFirst : .sourceFirst
    }
}

#if os(macOS)
public enum TintOption: String, CaseIterable, Identifiable, Sendable {
    case appIcon, none, accent, customImage
    public var id: String { rawValue }
}
#endif

@Observable @MainActor
public final class AppearanceManager {
    public static let shared = AppearanceManager()

    public static let sourceFontRange: ClosedRange<Double> = 12...28
    public static let translationFontRange: ClosedRange<Double> = 11...26
    public static let playerFontRange: ClosedRange<Double> = 12...28
    public static let playerOpacityRange: ClosedRange<Double> = 0...0.95
    public static let readingModeFontDelta: Double = 3

    private enum Keys {
        static let mode = "voxline.appearance.mode"
        #if os(macOS)
        static let wallpaperOpacity = "voxline.appearance.wallpaperOpacity"
        static let wallpaperSoftened = "voxline.appearance.wallpaperSoftened"
        #endif
        static let tintOption = "voxline.appearance.tintOption"
        static let tintOpacity = "voxline.appearance.tintOpacity"
        static let accentColor = "voxline.appearance.accentColor"
        static let subtitleFont = "voxline.appearance.proofreading.subtitleFont"
        static let translationTone = "voxline.appearance.proofreading.translationTone"
        static let playerStyle = "voxline.appearance.player.playerStyle"
        static let sourceFontSize = "voxline.appearance.proofreading.sourceFontSize"
        static let translationFontSize = "voxline.appearance.proofreading.translationFontSize"
        static let cueDensity = "voxline.appearance.proofreading.density"
        static let bilingualOrder = "voxline.appearance.proofreading.bilingualOrder"
        static let activeCueHighlight = "voxline.appearance.proofreading.activeHighlight"
        static let dimPlayedCues = "voxline.appearance.proofreading.dimPlayedCues"
        static let playerFontSize = "voxline.appearance.player.fontSize"
        static let playerBackgroundOpacity = "voxline.appearance.player.backgroundOpacity"
        static let playerPosition = "voxline.appearance.player.position"
        static let playerFollowsBilingualOrder = "voxline.appearance.player.followsBilingualOrder"
    }

    private let defaults: UserDefaults

    public var mode: AppearanceMode { didSet { defaults.set(mode.rawValue, forKey: Keys.mode) } }
    public var accentColorOption: AccentColorOption { didSet { defaults.set(accentColorOption.rawValue, forKey: Keys.accentColor) } }
    #if os(macOS)
    public var tintOption: TintOption {
        didSet {
            defaults.set(tintOption.rawValue, forKey: Keys.tintOption)
            if tintOption != .customImage { wallpaper = nil }
            wallpaperError = nil
        }
    }
    static let defaultWallpaperOpacity = 0.35
    static let tintRange = 0.0...0.08
    static let wallpaperRange = 0.0...0.45
    var wallpaperOpacity: Double {
        didSet {
            let bounded = Self.clamp(wallpaperOpacity, to: Self.wallpaperRange)
            if wallpaperOpacity != bounded { wallpaperOpacity = bounded; return }
            defaults.set(wallpaperOpacity, forKey: Keys.wallpaperOpacity)
        }
    }
    private(set) var wallpaperSoftened: Bool {
        didSet { defaults.set(wallpaperSoftened, forKey: Keys.wallpaperSoftened) }
    }
    private(set) var wallpaper: CGImage?
    private(set) var wallpaperBusy = false
    var wallpaperError: String?
    private var wallpaperURL = URL.applicationSupportDirectory.appending(path: "Voxline/Appearance/wallpaper.jpg")
    var hasWallpaperFile: Bool { FileManager.default.fileExists(atPath: wallpaperURL.path) }

    convenience init(defaults: UserDefaults, wallpaperURL: URL) {
        self.init(defaults: defaults)
        self.wallpaperURL = wallpaperURL
    }

    func loadWallpaper(importing source: URL? = nil, soften: Bool? = nil) async {
        guard !wallpaperBusy else { return }
        wallpaperBusy = true
        defer { wallpaperBusy = false }
        let softened = soften ?? wallpaperSoftened
        do {
            let image = try await WindowWallpaper.render(file: wallpaperURL, importing: source, soften: softened)
            if source != nil { tintOption = .customImage }
            wallpaperSoftened = softened
            wallpaper = image
            wallpaperError = nil
        } catch {
            wallpaperError = L("无法载入背景图片，请重新选择。") + " " + error.localizedDescription
        }
    }

    func removeWallpaper() {
        do {
            if hasWallpaperFile { try FileManager.default.removeItem(at: wallpaperURL) }
            tintOption = .none
            wallpaperSoftened = false
        } catch {
            wallpaperError = error.localizedDescription
        }
    }
    var windowOpacity: Double {
        get { tintOption == .customImage ? wallpaperOpacity : tintOpacity }
        set {
            if tintOption == .customImage { wallpaperOpacity = newValue }
            else { tintOpacity = newValue }
        }
    }

    public var tintOpacity: Double {
        didSet {
            let bounded = Self.clamp(tintOpacity, to: Self.tintRange)
            if tintOpacity != bounded { tintOpacity = bounded; return }
            defaults.set(tintOpacity, forKey: Keys.tintOpacity)
        }
    }
    #endif

    var proofreadingStyle: [String: String] {
        ["font": subtitleFont.rawValue, "tone": translationTone.rawValue,
         "backdrop": playerStyle.rawValue, "density": cueDensity.rawValue]
    }

    func applyProofreadingStyle(_ values: [String: String]) throws {
        guard let font = values["font"].flatMap(SubtitleFontDesign.init(rawValue:)),
              let tone = values["tone"].flatMap(TranslationTextTone.init(rawValue:)),
              let backdrop = values["backdrop"].flatMap(PlayerSubtitleStyle.init(rawValue:)),
              let density = values["density"].flatMap(CueDensity.init(rawValue:)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        subtitleFont = font
        translationTone = tone
        playerStyle = backdrop
        cueDensity = density
    }

    var subtitleFont: SubtitleFontDesign { didSet { defaults.set(subtitleFont.rawValue, forKey: Keys.subtitleFont) } }
    var translationTone: TranslationTextTone { didSet { defaults.set(translationTone.rawValue, forKey: Keys.translationTone) } }
    var playerStyle: PlayerSubtitleStyle { didSet { defaults.set(playerStyle.rawValue, forKey: Keys.playerStyle) } }
    public var sourceFontSize: Double {
        didSet {
            let clamped = Self.clamp(sourceFontSize, to: Self.sourceFontRange)
            if clamped != sourceFontSize { sourceFontSize = clamped; return }
            defaults.set(clamped, forKey: Keys.sourceFontSize)
        }
    }
    public var translationFontSize: Double {
        didSet {
            let clamped = Self.clamp(translationFontSize, to: Self.translationFontRange)
            if clamped != translationFontSize { translationFontSize = clamped; return }
            defaults.set(clamped, forKey: Keys.translationFontSize)
        }
    }
    public var cueDensity: CueDensity { didSet { defaults.set(cueDensity.rawValue, forKey: Keys.cueDensity) } }
    public var bilingualOrder: BilingualOrder { didSet { defaults.set(bilingualOrder.rawValue, forKey: Keys.bilingualOrder) } }
    public var activeCueHighlight: ActiveCueHighlight { didSet { defaults.set(activeCueHighlight.rawValue, forKey: Keys.activeCueHighlight) } }
    public var dimPlayedCues: Bool { didSet { defaults.set(dimPlayedCues, forKey: Keys.dimPlayedCues) } }

    public var playerFontSize: Double {
        didSet {
            let clamped = Self.clamp(playerFontSize, to: Self.playerFontRange)
            if clamped != playerFontSize { playerFontSize = clamped; return }
            defaults.set(clamped, forKey: Keys.playerFontSize)
        }
    }
    public var playerBackgroundOpacity: Double {
        didSet {
            let clamped = Self.clamp(playerBackgroundOpacity, to: Self.playerOpacityRange)
            if clamped != playerBackgroundOpacity { playerBackgroundOpacity = clamped; return }
            defaults.set(clamped, forKey: Keys.playerBackgroundOpacity)
        }
    }
    public var playerPosition: PlayerSubtitlePosition { didSet { defaults.set(playerPosition.rawValue, forKey: Keys.playerPosition) } }
    public var playerFollowsBilingualOrder: Bool { didSet { defaults.set(playerFollowsBilingualOrder, forKey: Keys.playerFollowsBilingualOrder) } }

    var listTranslationColor: Color {
        switch translationTone {
        case .amber: .voxlineTranslationText
        case .accent: accentColor.mix(with: .primary, by: 0.32)
        case .neutral: .primary.opacity(0.8)
        }
    }

    var playerTranslationColor: Color {
        switch translationTone {
        case .amber: Color(red: 1, green: 0.82, blue: 0.35)
        case .accent: accentColor.mix(with: .white, by: 0.55)
        case .neutral: .white
        }
    }

    public var accentColor: Color { accentColorOption.color }
    public var tintOverride: Color? { accentColorOption.tintOverride }

    public var activePreset: ProofreadingPreset? {
        ProofreadingPreset.allCases.first { preset in
            preset.sourceFontSize == sourceFontSize &&
            preset.translationFontSize == translationFontSize &&
            preset.density == cueDensity &&
            preset.bilingualOrder == bilingualOrder
        }
    }

    public var effectivePlayerBilingualOrder: BilingualOrder {
        playerFollowsBilingualOrder ? bilingualOrder : .sourceFirst
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        playerStyle = defaults.string(forKey: Keys.playerStyle).flatMap(PlayerSubtitleStyle.init(rawValue:)) ?? .card
        translationTone = defaults.string(forKey: Keys.translationTone).flatMap(TranslationTextTone.init(rawValue:)) ?? .amber
        subtitleFont = defaults.string(forKey: Keys.subtitleFont).flatMap(SubtitleFontDesign.init(rawValue:)) ?? .standard
        mode = AppearanceMode(rawValue: defaults.integer(forKey: Keys.mode)) ?? .system
        accentColorOption = defaults.string(forKey: Keys.accentColor).flatMap(AccentColorOption.init(rawValue:)) ?? .system
        #if os(macOS)
        tintOption = defaults.string(forKey: Keys.tintOption).flatMap(TintOption.init(rawValue:)) ?? .appIcon
        wallpaperOpacity = Self.clamp(defaults.object(forKey: Keys.wallpaperOpacity) as? Double ?? Self.defaultWallpaperOpacity, to: Self.wallpaperRange)
        wallpaperSoftened = defaults.bool(forKey: Keys.wallpaperSoftened)
        tintOpacity = Self.clamp(defaults.object(forKey: Keys.tintOpacity) as? Double ?? 0.05, to: Self.tintRange)
        #endif
        sourceFontSize = Self.clamp((defaults.object(forKey: Keys.sourceFontSize) as? Double) ?? 16, to: Self.sourceFontRange)
        translationFontSize = Self.clamp((defaults.object(forKey: Keys.translationFontSize) as? Double) ?? 14, to: Self.translationFontRange)
        cueDensity = defaults.string(forKey: Keys.cueDensity).flatMap(CueDensity.init(rawValue:)) ?? .standard
        bilingualOrder = defaults.string(forKey: Keys.bilingualOrder).flatMap(BilingualOrder.init(rawValue:)) ?? .sourceFirst
        activeCueHighlight = defaults.string(forKey: Keys.activeCueHighlight).flatMap(ActiveCueHighlight.init(rawValue:)) ?? .backgroundAndBar
        dimPlayedCues = (defaults.object(forKey: Keys.dimPlayedCues) as? Bool) ?? true
        playerFontSize = Self.clamp((defaults.object(forKey: Keys.playerFontSize) as? Double) ?? 16, to: Self.playerFontRange)
        playerBackgroundOpacity = Self.clamp((defaults.object(forKey: Keys.playerBackgroundOpacity) as? Double) ?? 0.55, to: Self.playerOpacityRange)
        playerPosition = defaults.string(forKey: Keys.playerPosition).flatMap(PlayerSubtitlePosition.init(rawValue:)) ?? .bottom
        playerFollowsBilingualOrder = (defaults.object(forKey: Keys.playerFollowsBilingualOrder) as? Bool) ?? true
    }

    public func effectiveSourceFontSize(readingMode: Bool) -> CGFloat {
        CGFloat(sourceFontSize + (readingMode ? Self.readingModeFontDelta : 0))
    }

    public func effectiveTranslationFontSize(readingMode: Bool) -> CGFloat {
        CGFloat(translationFontSize + (readingMode ? Self.readingModeFontDelta : 0))
    }

    public func applyPreset(_ preset: ProofreadingPreset) {
        sourceFontSize = preset.sourceFontSize
        translationFontSize = preset.translationFontSize
        cueDensity = preset.density
        bilingualOrder = preset.bilingualOrder
    }

    public func resetTheme() {
        mode = .system
        accentColorOption = .system
        #if os(macOS)
        tintOption = .appIcon
        tintOpacity = 0.05
        wallpaperOpacity = Self.defaultWallpaperOpacity
        wallpaperSoftened = false
        #endif
    }

    public func resetProofreading() {
        translationTone = .amber
        subtitleFont = .standard
        applyPreset(.standard)
        activeCueHighlight = .backgroundAndBar
        dimPlayedCues = true
    }

    public func resetPlayerSubtitles() {
        playerStyle = .card
        playerFontSize = 16
        playerBackgroundOpacity = 0.55
        playerPosition = .bottom
        playerFollowsBilingualOrder = true
    }

    public func resetAll() {
        resetTheme()
        resetProofreading()
        resetPlayerSubtitles()
    }

    #if os(macOS)
    public func resolvedTintColor(opacity: Double? = nil) -> Color? {
        guard tintOption == .appIcon || tintOption == .accent else { return nil }
        let concentration = opacity ?? tintOpacity
        return concentration > 0 ? (tintOption == .accent ? accentColor : Color.voxlineGlacierAzure).opacity(concentration) : nil
    }
    #endif

    private static func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        min(max(value.isFinite ? value : range.lowerBound, range.lowerBound), range.upperBound)
    }
}

#if os(macOS)
public struct MainWindowAmbientBackground: View {
    public var opacity: Double?
    private var manager = AppearanceManager.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(opacity: Double? = nil) { self.opacity = opacity }

    public var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            if !reduceTransparency, manager.tintOption == .customImage, let image = manager.wallpaper {
                GeometryReader { geometry in
                    Image(decorative: image, scale: 1)
                        .resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped().opacity(opacity ?? manager.wallpaperOpacity)
                }
            } else if !reduceTransparency, let tint = manager.resolvedTintColor(opacity: opacity) {
                LinearGradient(colors: [tint, tint.opacity(0.35)], startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(colors: [tint.opacity(0.75), .clear], center: .topTrailing, startRadius: 0, endRadius: 680)
            }
        }
        .task(id: manager.tintOption) {
            if manager.tintOption == .customImage, manager.wallpaper == nil, manager.wallpaperError == nil {
                await manager.loadWallpaper()
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

@MainActor
public final class VoxlineIconManager {
    public static let shared = VoxlineIconManager()
    private let appIcon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap(NSImage.init(contentsOf:))
    private init() {}

    public func ensureDockIconIsSet() {
        if let appIcon { NSApplication.shared.applicationIconImage = appIcon }
    }
}
#endif
