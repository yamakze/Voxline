import Foundation
import VoxlineCore

@MainActor
struct CommonGlossaryStore {
    static let shared = CommonGlossaryStore(defaults: .standard)
    private let defaults: UserDefaults
    private let prefix = "voxline.translation.glossary."

    init(defaults: UserDefaults) {
        self.defaults = defaults
        // Move existing language dictionaries once. A more recent edit always wins.
        let oldPrefix = "translation.glossary."
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(oldPrefix) {
            let newKey = prefix + key.dropFirst(oldPrefix.count)
            if defaults.object(forKey: newKey) == nil { defaults.set(value, forKey: newKey) }
            defaults.removeObject(forKey: key)
        }
    }

    func terms(for language: String) throws -> [TranslationGlossaryEntry] {
        guard let value = defaults.object(forKey: prefix + language) else { return [] }
        guard let data = value as? Data else { throw DomainValidationError.invalidTranslationBrief }
        let terms = try JSONDecoder().decode([TranslationGlossaryEntry].self, from: data)
        try TranslationBrief(glossary: terms).validate()
        return terms
    }

    func save(_ terms: [TranslationGlossaryEntry], for language: String) throws {
        try TranslationBrief(glossary: terms).validate()
        defaults.set(try JSONEncoder().encode(terms), forKey: prefix + language)
    }
}
