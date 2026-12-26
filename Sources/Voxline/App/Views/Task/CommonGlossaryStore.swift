import Foundation
import Observation
import VoxlineWorkflow
import VoxlineCore

@Observable @MainActor
final class CommonGlossaryStore {
    static let shared = CommonGlossaryStore(defaults: .standard)
    private let defaults: UserDefaults
    let sync: PreferenceSync

    init(defaults: UserDefaults) {
        self.defaults = defaults
        sync = PreferenceSync(defaults: defaults, domain: .glossaries)
    }

    static let prefix = "voxline.translation.glossary."

    func terms(for language: String) throws -> [TranslationGlossaryEntry] {
        try Self.terms(for: language, defaults: defaults)
    }

    static func terms(for language: String, defaults: UserDefaults) throws -> [TranslationGlossaryEntry] {
        guard let value = defaults.object(forKey: Self.prefix + language) else { return [] }
        guard let data = value as? Data else { throw DomainValidationError.invalidTranslationBrief }
        let terms = try JSONDecoder().decode([TranslationGlossaryEntry].self, from: data)
        try TranslationBrief(glossary: terms).validate()
        return terms
    }

    func save(_ terms: [TranslationGlossaryEntry], for language: String) throws {
        try TranslationBrief(glossary: terms).validate()
        defaults.set(try JSONEncoder().encode(terms), forKey: Self.prefix + language)
        sync.localChange()
    }
}
