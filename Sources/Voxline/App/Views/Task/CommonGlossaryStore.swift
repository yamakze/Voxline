import Foundation
import VoxlineCore

@MainActor
struct CommonGlossaryStore {
    static let shared = CommonGlossaryStore(defaults: .standard)
    let defaults: UserDefaults
    private let prefix = "voxline.translation.glossary."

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
