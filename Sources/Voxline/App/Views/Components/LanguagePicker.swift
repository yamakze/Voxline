import SwiftUI

@MainActor
struct LanguagePicker: View {
    let title: String
    @Binding var selection: String
    let prompt: String?
    private static let defaultIdentifiers = Locale.LanguageCode.isoLanguageCodes.map(\.identifier) + ["zh-Hans", "zh-Hant"]
    private static var cachedLocale = Locale.current.identifier
    private static var cachedOptions: [[String]: [(id: String, name: String)]] = [:]
    private let options: [(id: String, name: String)]

    init(title: String, selection: Binding<String>, identifiers: [String] = Self.defaultIdentifiers, prompt: String? = nil) {
        self.title = title
        self.prompt = prompt
        _selection = selection
        let locale = Locale.current.identifier
        if Self.cachedLocale != locale {
            Self.cachedLocale = locale
            Self.cachedOptions.removeAll(keepingCapacity: true)
        }
        if let cached = Self.cachedOptions[identifiers] {
            options = cached
        } else {
            let localized = Set(identifiers).map { (id: $0, name: Self.name($0)) }.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            Self.cachedOptions[identifiers] = localized
            options = localized
        }
    }

    var body: some View {
        Picker(title, selection: $selection) {
            if let prompt { Text(prompt).tag("") }
            if (prompt == nil || !selection.isEmpty) && !options.contains(where: { $0.id == selection }) {
                Text(String(localized: "未识别的语言：\(selection)", bundle: appLocalizationBundle)).tag(selection)
            }
            ForEach(options, id: \.id) { option in
                Text(option.name).tag(option.id)
            }
        }
    }

    static func name(_ identifier: String) -> String {
        switch identifier {
        case "zh-Hans": String(localized: "简体中文", bundle: appLocalizationBundle)
        case "zh-Hant": String(localized: "繁体中文", bundle: appLocalizationBundle)
        case "no-Bokmål": Locale.current.localizedString(forIdentifier: "nb") ?? identifier
        case "no-Nynorsk": Locale.current.localizedString(forIdentifier: "nn") ?? identifier
        case "ku-Kurmanji": Locale.current.localizedString(forIdentifier: "kmr") ?? identifier
        case "ku-Sorani": Locale.current.localizedString(forIdentifier: "ckb") ?? identifier
        default: Locale.current.localizedString(forIdentifier: identifier) ?? identifier
        }
    }
}
