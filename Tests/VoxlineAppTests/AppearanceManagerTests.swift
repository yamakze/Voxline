import Foundation
import Testing
@testable import VoxlineApp
import VoxlineCore

@Suite("Appearance preferences, presets, and proofreading isolation")
@MainActor
struct AppearanceManagerTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "dev.voxline.tests.appearance.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    @Test func defaultsMatchBaselineAndPersistAcrossReloadIncludingExplicitZero() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("keep-me", forKey: "voxline.unrelated.setting")

        let manager = AppearanceManager(defaults: defaults)
        #expect(manager.mode == .system)
        #expect(manager.accentColorOption == .system)
        #expect(manager.sourceFontSize == 16)
        #expect(manager.translationFontSize == 14)
        #expect(manager.cueDensity == .standard)
        #expect(manager.bilingualOrder == .sourceFirst)
        #expect(manager.activeCueHighlight == .backgroundAndBar)
        #expect(manager.dimPlayedCues == true)
        #expect(manager.playerFontSize == 16)
        #expect(manager.playerBackgroundOpacity == 0.55)
        #expect(manager.playerPosition == .bottom)
        #expect(manager.activePreset == .standard)

        // Persist modified values including explicit 0 opacity and out-of-range clamping.
        manager.mode = .dark
        manager.accentColorOption = .teal
        manager.sourceFontSize = 99
        manager.translationFontSize = 18
        manager.cueDensity = .comfortable
        manager.bilingualOrder = .translationFirst
        manager.activeCueHighlight = .textEmphasis
        manager.dimPlayedCues = false
        manager.subtitleFont = .serif
        manager.translationTone = .neutral
        manager.playerStyle = .gradient
        manager.playerFontSize = 20
        manager.playerBackgroundOpacity = 0
        manager.playerPosition = .top
        #if os(macOS)
        manager.tintOption = .appIcon
        manager.tintOpacity = 0
        #endif

        let reloaded = AppearanceManager(defaults: defaults)
        #expect(reloaded.mode == .dark)
        #expect(reloaded.accentColorOption == .teal)
        #expect(reloaded.sourceFontSize == AppearanceManager.sourceFontRange.upperBound)
        #expect(reloaded.translationFontSize == 18)
        #expect(reloaded.cueDensity == .comfortable)
        #expect(reloaded.bilingualOrder == .translationFirst)
        #expect(reloaded.activeCueHighlight == .textEmphasis)
        #expect(reloaded.dimPlayedCues == false)
        #expect(reloaded.subtitleFont == .serif)
        #expect(reloaded.translationTone == .neutral)
        #expect(reloaded.playerStyle == .gradient)
        #expect(reloaded.playerFontSize == 20)
        #expect(reloaded.playerBackgroundOpacity == 0)
        #expect(reloaded.playerPosition == .top)
        #if os(macOS)
        #expect(reloaded.tintOpacity == 0)
        #expect(reloaded.resolvedTintColor() == nil)
        #endif
        #expect(defaults.string(forKey: "voxline.unrelated.setting") == "keep-me")
    }

    @Test func presetsDerivationFineTuningAndReadingModeDeltaNeverOverwriteBase() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let manager = AppearanceManager(defaults: defaults)
        manager.mode = .light
        manager.playerPosition = .top

        for preset in ProofreadingPreset.allCases {
            manager.applyPreset(preset)
            #expect(manager.activePreset == preset)
            // Applying proofreading presets must not overwrite theme or player preferences.
            #expect(manager.mode == .light)
            #expect(manager.playerPosition == .top)
        }

        // Fine-tuning turns derived preset into nil ("Custom").
        manager.applyPreset(.compact)
        #expect(manager.activePreset == .compact)
        manager.sourceFontSize += 1
        #expect(manager.activePreset == nil)

        // Reading mode applies a non-destructive +3 pt delta without mutating persisted preferences.
        let baseSource = manager.sourceFontSize
        let baseTranslation = manager.translationFontSize
        #expect(manager.effectiveSourceFontSize(readingMode: false) == CGFloat(baseSource))
        #expect(manager.effectiveSourceFontSize(readingMode: true) == CGFloat(baseSource + AppearanceManager.readingModeFontDelta))
        #expect(manager.effectiveTranslationFontSize(readingMode: true) == CGFloat(baseTranslation + AppearanceManager.readingModeFontDelta))
        #expect(manager.sourceFontSize == baseSource)
        #expect(manager.translationFontSize == baseTranslation)
    }

    @Test func groupAndFullResetsPreserveUnrelatedDefaults() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "voxline.sync.unrelated")

        let manager = AppearanceManager(defaults: defaults)
        manager.mode = .dark
        manager.accentColorOption = .orange
        manager.applyPreset(.translationFirst)
        manager.dimPlayedCues = false
        manager.playerPosition = .top
        manager.playerFontSize = 22
        manager.playerBackgroundOpacity = 0.1

        manager.subtitleFont = .rounded
        manager.translationTone = .accent
        manager.playerStyle = .gradient
        manager.resetProofreading()
        #expect(manager.subtitleFont == .standard)
        #expect(manager.translationTone == .amber)
        #expect(manager.playerStyle == .gradient)
        #expect(manager.activePreset == .standard)
        #expect(manager.dimPlayedCues == true)
        #expect(manager.mode == .dark)
        #expect(manager.playerPosition == .top)

        manager.resetPlayerSubtitles()
        #expect(manager.playerStyle == .card)
        #expect(manager.playerPosition == .bottom)
        #expect(manager.playerFontSize == 16)
        #expect(manager.playerBackgroundOpacity == 0.55)
        #expect(manager.mode == .dark)

        manager.resetAll()
        #expect(manager.mode == .system)
        #expect(manager.accentColorOption == .system)
        #expect(defaults.bool(forKey: "voxline.sync.unrelated") == true)
    }

    @Test func preferenceChangesDoNotAlterProofreadingSessionDraftsOrSRTExport() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var cue = try SubtitleCue(id: UUID(), startMilliseconds: 0, endMilliseconds: 2_000, sourceText: "Hello world")
        cue.translation = .succeeded(text: "你好世界", sourceRevision: 1)
        let cues = [cue]
        let session = ProofreadingSession(previewKind: .bilingual)
        session.updateSubtitles(cues)
        session.searchQuery = "Hello"
        session.beginEditing(cues[0])
        session.sourceDraft = "Edited source"
        session.translationDraft = "编辑后的译文"

        let beforeSRT = try SubtitleExporter.generateSRT(cues: cues, kind: .bilingual)

        let manager = AppearanceManager(defaults: defaults)
        manager.applyPreset(.translationFirst)
        manager.playerPosition = .top
        manager.playerFontSize = 24

        // Session drafts, search, and SRT export order remain identical.
        #expect(session.searchQuery == "Hello")
        #expect(session.sourceDraft == "Edited source")
        #expect(session.translationDraft == "编辑后的译文")
        #expect(try SubtitleExporter.generateSRT(cues: cues, kind: .bilingual) == beforeSRT)
    }
}
