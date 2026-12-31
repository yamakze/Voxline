#if DEBUG && os(iOS) && targetEnvironment(simulator)
import Foundation
import VoxlineCore
import VoxlineMedia

enum IOSPreviewScene: String {
    case empty, tasks, detail, proofreading, settings
    case resolvers = "settings.resolvers"
    case storage = "settings.storage"
    case appearance = "settings.appearance"

    enum SettingsDestination { case resolvers, storage, appearance }

    var settingsDestination: SettingsDestination? {
        switch self {
        case .resolvers: .resolvers
        case .storage: .storage
        case .appearance: .appearance
        default: nil
        }
    }

    static let current: Self? = {
        guard ["dev.voxline.ios.preview", "dev.voxline.ios.uitest"].contains(Bundle.main.bundleIdentifier ?? ""),
              let name = ProcessInfo.processInfo.environment["VOXLINE_SCENE"] else { return nil }
        guard let scene = Self(rawValue: name) else { preconditionFailure("Unknown scene: \(name)") }
        return scene
    }()

    @MainActor
    func seed(_ library: IOSTaskLibrary) async throws {
        guard self != .empty else { return }
        let store = ManagedMediaStore.shared
        let container = try store.createLeasedContainer()
        defer { container.lease.release() }
        let video = container.url.appending(path: "Harbour.mov")
        let fixture = ProcessInfo.processInfo.environment["VOXLINE_TEST_VIDEO"]
        if let fixture {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture), to: video)
        } else {
            try FileManager.default.moveItem(at: URL.documentsDirectory.appending(path: "preview.mov"), to: video)
        }
        let inspection = try await MediaInspector.shared.inspect(video)
        guard let track = inspection.audioTracks.first(where: \.isDecodable) else { throw MediaAccessError.invalidAudioTrack }
        let media = try inspection.identity(audioTrackID: track.id)
        let clip = TaskMediaItem(title: "Harbour", kind: .video, source: .associated(media))
        try await LocalMediaStore.shared.save(mediaID: clip.id, identity: media, url: video)
        var task = ProcessingTask(title: "Field Notes", items: [clip])
        let lines = [
            ("The harbour at dawn.", "清晨的港口。"),
            ("The first ferry is already on its way across the bay, long before the city wakes up.", "城市还没有醒来，第一班渡轮就已驶向海湾的另一边。"),
            ("Listen.", "听。"), ("Can you hear the waves?", "听见海浪声了吗？")
        ]
        func entries(_ column: KeyPath<(String, String), String>) -> [SubtitleImportEntry] {
            (0..<16).map { i in
                let line = lines[i % lines.count]
                return SubtitleImportEntry(startMilliseconds: media.durationMilliseconds * Int64(i) / 16,
                    endMilliseconds: media.durationMilliseconds * Int64(i + 1) / 16, text: line[keyPath: column])
            }
        }
        let original = try task.importOriginalSubtitles(mediaID: clip.id, entries: entries(\.0),
            origin: .file(name: "Harbour.srt"), comparedTo: clip)
        let translations = SubtitleTranslationImport.assignments(entries: entries(\.1), cues: original.cues)
        try task.items[0].importTranslations(translations, comparedTo: original.cues)
        if fixture != nil {
            // Editing requires a real base snapshot. Keep it outside the persistent task directory.
            try library.storage.save(task, at: FileManager.default.temporaryDirectory.appending(path: "\(task.id).voxline"))
            return
        }
        try library.save(ProcessingTask(title: "Interview · A long title for testing line breaks and truncation on smaller screens",
            items: [.init(title: "Interview.wav", kind: .audio, source: .unassociated, status: .failed(reason: "Missing audio"))]))
        try library.save(ProcessingTask(title: "Draft"))
        try library.save(task)

        if self == .storage {
            for _ in 0..<25 {
                let unused = try store.createLeasedContainer()
                defer { unused.lease.release() }
                try FileManager.default.copyItem(at: video, to: unused.url.appending(path: "Unused.mov"))
                let cache = URL.cachesDirectory.appending(path: AudioExtractor.directoryPath).appending(path: UUID().uuidString)
                try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
                try Data(count: 4096).write(to: cache.appending(path: "chunk.pcm"))
            }
        }
    }
}
#endif
