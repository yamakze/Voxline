import Foundation
import Observation
import VoxlineCore
import VoxlineMedia

@Observable @MainActor
public final class TaskSyncCoordinator {
    public private(set) var isEnabled = false
    public private(set) var folderURL: URL?
    public private(set) var syncOriginalMedia = false
    public private(set) var errorMessage: String?
    public private(set) var isChanging = false
    public private(set) var isCopyingOriginalMedia = false
    private var systemFileStates: [URL: FileState] = [:]
    public private(set) var fileStates: [URL: FileState] = [:]

    private func rebuildFileStates() {
        var states = systemFileStates
        if let documents = library.sharedDocuments {
            for url in documents.pendingURLs where states[url] != .conflict { states[url] = .waitingForUpload }
            for (url, error) in documents.publicationErrors {
                switch error {
                case .conflict: states[url] = .conflict
                case .failed(let message): if states[url] != .conflict { states[url] = .failed(message) }
                }
            }
        }
        if states != fileStates { fileStates = states }
    }
    public enum FileState: Equatable, Sendable {
        case available, waitingForUpload, uploading, notDownloaded, downloading, synced, conflict, failed(String)
    }
    public struct MigrationSummary: Sendable {
        public let taskCount: Int
        public let mediaCount: Int
        public let mediaBytes: Int64
    }
    private struct Stored: Codable {
        let folderBookmark: Data
        let syncOriginalMedia: Bool
    }
    private let library: TaskLibrary
    private let storageURL: URL
    private let mediaStore: LocalMediaStore
    private let inspector: MediaInspector
    private var presenter: SharedFolderPresenter?
    private var query: NSMetadataQuery?
    private var observations: [NSObjectProtocol] = []
    private var scopedURL: URL?
    private struct DocumentRevision: Equatable, Sendable {
        let modifiedAt: Date?
        let byteCount: Int?
        let isDownloaded: Bool
        let hasConflict: Bool
    }
    @ObservationIgnored private var documentRevisions: [URL: DocumentRevision] = [:]
    @ObservationIgnored private var revisionAccessTimes: [URL: UInt64] = [:]
    @ObservationIgnored private var revisionAccessTick: UInt64 = 0
    @ObservationIgnored private var refreshWork: Task<Void, Never>?
    @ObservationIgnored private var changedURLs = Set<URL>()
    @ObservationIgnored private var needsDirectoryScan = false
    @ObservationIgnored private var refreshGeneration = UUID()
    private var didRestore = false
    private var pendingOriginalUploads: [ProcessingTask] = []
    private var originalMediaWork: (id: UUID, task: Task<Void, Never>)?

    public init(library: TaskLibrary, storageURL: URL? = nil, mediaStore: LocalMediaStore = .shared, inspector: MediaInspector = .shared) {
        self.library = library
        self.storageURL = storageURL ?? URL.applicationSupportDirectory.appendingPathComponent("Voxline/TaskSync.json")
        self.mediaStore = mediaStore
        self.inspector = inspector
        library.onMediaSourcesSaved = { [weak self] task in self?.scheduleOriginalUpload(task) }
    }

    nonisolated private static func resolveStoredBookmark(at storageURL: URL) throws -> (url: URL, originals: Bool, stale: Bool)? {
        let data: Data
        do { data = try Data(contentsOf: storageURL) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        let stored = try JSONDecoder().decode(Stored.self, from: data)
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = [.withoutUI]
        #endif
        let url = try URL(resolvingBookmarkData: stored.folderBookmark, options: options, bookmarkDataIsStale: &stale)
        return (url, stored.syncOriginalMedia, stale)
    }

    public func restore() {
        guard !didRestore else { return }
        didRestore = true
        do {
            guard let resolved = try Self.resolveStoredBookmark(at: storageURL) else { return }
            try activate(resolved.url, originals: resolved.originals)
            if resolved.stale { try persist(folder: resolved.url, originals: resolved.originals) }
        } catch { errorMessage = String(localized: "同步恢复失败：\(error.localizedDescription)", bundle: voxlineLocalizationBundle) }
    }

    /// Off-main-actor startup restore that resolves bookmarks and activates sync without stalling launch UI.
    public func restoreAsync() async {
        guard !didRestore else { return }
        didRestore = true
        let storage = storageURL
        do {
            guard let resolved = try await Task.detached(priority: .utility, operation: {
                try Self.resolveStoredBookmark(at: storage)
            }).value else { return }
            try await activateAsync(resolved.url, originals: resolved.originals)
            if resolved.stale { try await persistAsync(folder: resolved.url, originals: resolved.originals) }
        } catch { errorMessage = String(localized: "同步恢复失败：\(error.localizedDescription)", bundle: voxlineLocalizationBundle) }
    }

    public func migrationSummary() throws -> MigrationSummary {
        guard library.protectedTaskID == nil else { throw SharedDocumentError.busy }
        var media: [String: Int64] = [:]
        for entry in library.entries {
            guard let task = entry.task, entry.error == nil else { throw SharedDocumentError.downloadRequired }
            for item in task.items {
                if let identity = item.media { media[identity.fingerprint + "." + (identity.fileName as NSString).pathExtension.lowercased()] = identity.byteCount }
            }
        }
        return .init(taskCount: library.entries.count, mediaCount: media.count, mediaBytes: media.values.reduce(0, +))
    }

    /// Explicit enable migrates complete documents. A collision keeps both existing files intact.
    public func enable(folder: URL, originals: Bool) async throws {
        guard !isChanging, originalMediaWork == nil, library.protectedTaskID == nil else { throw SharedDocumentError.busy }
        isChanging = true
        defer { isChanging = false }
        do {
            if isEnabled { try await disableAsync() }
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }
            let documents = try await SharedTaskDocuments.open(
                directory: folder.appendingPathComponent("Tasks", isDirectory: true),
                recoveryDirectory: library.tasksDirectory.appendingPathComponent("SyncRecovery", isDirectory: true))
            let tasks = try library.entries.map { entry in
                guard let task = entry.task, entry.error == nil else { throw SharedDocumentError.downloadRequired }
                return task
            }
            for task in tasks {
                let target = documents.directory.appendingPathComponent(task.id.uuidString).appendingPathExtension("voxline")
                let data = try await Task.detached(priority: .utility) { try TaskDocumentCodec.encode(task) }.value
                let exists = await Task.detached(priority: .utility) { FileManager.default.fileExists(atPath: target.path) }.value
                if exists {
                    var existing = try await documents.readTaskAsync(target)
                    existing.interruptRunningItems()
                    var expected = task
                    expected.interruptRunningItems()
                    guard existing == expected else { throw SharedDocumentError.changed }
                } else {
                    try await documents.writeValidatedAsync(data, to: target)
                }
            }
            if originals { try await uploadOriginals(tasks, folder: folder, skipUnassociatedForeignItems: true) }
            try await persistAsync(folder: folder, originals: originals)
            try await activateAsync(folder, originals: originals, existingDocuments: documents)
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription; throw error }
    }

    public func disable() throws {
        cancelOriginalMediaUpload()
        guard library.protectedTaskID == nil else { throw SharedDocumentError.busy }
        try library.publishSharedCheckpoints()
        // Downloaded complete copies are required before revoking directory access.
        for entry in library.entries where entry.url.map({ library.sharedDocuments?.contains($0) == true }) == true {
            guard let task = entry.task, entry.error == nil else { throw SharedDocumentError.downloadRequired }
            guard let url = entry.url, let documents = library.sharedDocuments else { throw SharedDocumentError.missingFolder }
            var current = try documents.readTask(url, recordSnapshot: false)
            current.interruptRunningItems()
            guard current == task else { throw SharedDocumentError.changed }
            try Self.restoreLocalTaskAndBackups(task: task, tasksDirectory: library.tasksDirectory, backupsDirectory: library.backupsDirectory)
        }
        if FileManager.default.fileExists(atPath: storageURL.path) { try FileManager.default.removeItem(at: storageURL) }
        stopObserving()
        try library.connectSharedDocuments(nil)
        clearSyncState()
    }

    public func disableAsync() async throws {
        guard library.protectedTaskID == nil else { throw SharedDocumentError.busy }
        let wasChanging = isChanging
        isChanging = true
        defer { isChanging = wasChanging }
        await cancelAndAwaitOriginalMediaUpload()
        try await library.publishSharedCheckpointsAsync()
        let sharedEntries = library.entries.filter { $0.url.map { library.sharedDocuments?.contains($0) == true } == true }
        for entry in sharedEntries {
            guard let task = entry.task, entry.error == nil else { throw SharedDocumentError.downloadRequired }
            guard let url = entry.url, let documents = library.sharedDocuments else { throw SharedDocumentError.missingFolder }
            var current = try await documents.readTaskAsync(url, recordSnapshot: false)
            current.interruptRunningItems()
            guard current == task else { throw SharedDocumentError.changed }
            let tasksDir = library.tasksDirectory
            let backupsDir = library.backupsDirectory
            try await Task.detached(priority: .utility) {
                try Self.restoreLocalTaskAndBackups(task: task, tasksDirectory: tasksDir, backupsDirectory: backupsDir)
            }.value
        }
        let storage = storageURL
        try await Task.detached(priority: .utility) {
            if FileManager.default.fileExists(atPath: storage.path) { try FileManager.default.removeItem(at: storage) }
        }.value
        stopObserving()
        try await library.connectSharedDocumentsAsync(nil)
        clearSyncState()
    }

    private struct SyncedOriginalResolver: CloudOriginalMediaResolver {
        let folder: URL
        let inspector: MediaInspector

        func resolveOriginal(for identity: MediaIdentity) async throws -> URL? {
            let target = TaskSyncCoordinator.originalURL(identity, folder: folder)
            switch UbiquitousPath.presence(of: target) {
            case .missing:
                return nil
            case .placeholder(let existing):
                try? FileManager.default.startDownloadingUbiquitousItem(at: existing)
                throw MediaAccessError.cloudDownloadRequired(identity.fileName)
            case .downloaded:
                let actual = try await inspector.inspect(target).identity(audioTrackID: identity.audioTrackID)
                guard identity.matchesContent(of: actual) else { throw MediaAccessError.fileChanged }
                return target
            }
        }
    }

    private func clearSyncState() {
        let store = mediaStore
        Task { await store.setCloudOriginalResolver(nil) }
        if let scopedURL { scopedURL.stopAccessingSecurityScopedResource() }
        scopedURL = nil; folderURL = nil; isEnabled = false; systemFileStates = [:]; syncOriginalMedia = false
        rebuildFileStates()
        errorMessage = nil
    }

    nonisolated private static func restoreLocalTaskAndBackups(task: ProcessingTask, tasksDirectory: URL, backupsDirectory: URL) throws {
        let localURL = tasksDirectory.appendingPathComponent(task.id.uuidString).appendingPathExtension("voxline")
        let taskBackups = backupsDirectory.appendingPathComponent(task.id.uuidString, isDirectory: true)
        let backups = FileManager.default.fileExists(atPath: taskBackups.path)
            ? try FileManager.default.contentsOfDirectory(at: taskBackups, includingPropertiesForKeys: nil).filter { $0.pathExtension == "voxline" } : []
        for backup in backups {
            let local = try TaskDocumentCodec.decode(Data(contentsOf: backup))
            guard local.id == task.id else { throw SharedDocumentError.changed }
            if local != task {
                let copy = try local.duplicated()
                let copyURL = tasksDirectory.appendingPathComponent(copy.id.uuidString).appendingPathExtension("voxline")
                try TaskDocumentCodec.encode(copy).write(to: copyURL, options: .atomic)
                // Consume only a backup whose distinct contents have been durably recovered.
                try FileManager.default.removeItem(at: backup)
            }
        }
        try TaskDocumentCodec.encode(task).write(to: localURL, options: .atomic)
        for backup in backups where FileManager.default.fileExists(atPath: backup.path) {
            try FileManager.default.removeItem(at: backup)
        }
    }

    public func setOriginalMediaSync(_ enabled: Bool) async throws {
        guard !isChanging, library.protectedTaskID == nil else { throw SharedDocumentError.busy }
        guard let folderURL, isEnabled else { throw SharedDocumentError.missingFolder }
        if enabled && originalMediaWork != nil { throw SharedDocumentError.busy }
        isChanging = true
        defer { isChanging = false }
        if !enabled { await cancelAndAwaitOriginalMediaUpload() }
        do {
            if enabled {
                let tasks = try library.entries.map { entry in
                    guard let task = entry.task, entry.error == nil else { throw SharedDocumentError.downloadRequired }
                    return task
                }
                try await uploadOriginals(tasks, folder: folderURL, skipUnassociatedForeignItems: true)
            }
            try await persistAsync(folder: folderURL, originals: enabled)
            syncOriginalMedia = enabled
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription; throw error }
    }

    public func cancelOriginalMediaUpload() {
        pendingOriginalUploads.removeAll()
        originalMediaWork?.task.cancel()
        if originalMediaWork == nil { isCopyingOriginalMedia = false }
    }

    private func cancelAndAwaitOriginalMediaUpload() async {
        pendingOriginalUploads.removeAll()
        while let active = originalMediaWork {
            active.task.cancel()
            await active.task.value
        }
        isCopyingOriginalMedia = false
    }

    public func requestDownload(_ url: URL) throws {
        try SharedTaskDocuments.requestDownload(url)
        scheduleRefresh(changed: [url])
    }

    /// A downloaded original is associated only after checking its content and selected track.
    public func associateOriginal(for item: TaskMediaItem) async throws {
        guard let folderURL, let identity = item.media else { throw SharedDocumentError.missingFolder }
        let url = Self.originalURL(identity, folder: folderURL)
        try SharedTaskDocuments.requestDownload(url)
        switch UbiquitousPath.presence(of: url) {
        case .placeholder:
            throw SharedDocumentError.downloadRequired
        case .missing:
            throw MediaAccessError.missingFile(identity.fileName)
        case .downloaded:
            break
        }
        let actual = try await inspector.inspect(url).identity(audioTrackID: identity.audioTrackID)
        guard identity.matchesContent(of: actual) else { throw MediaAccessError.fileChanged }
        try await mediaStore.save(mediaID: item.id, identity: identity, url: url)
    }

    /// The user retry publishes pending documents, then rereads actual system state.
    public func retryPublication() throws {
        do {
            try library.publishSharedCheckpoints()
            refresh()
        } catch {
            refresh()
            errorMessage = error.localizedDescription
            throw error
        }
    }

    public func retryPublicationAsync() async throws {
        do {
            try await library.publishSharedCheckpointsAsync()
            refresh()
        } catch {
            refresh()
            errorMessage = error.localizedDescription
            throw error
        }
    }

    public func refresh() {
        documentRevisions = [:] // An explicit refresh also retries files without a metadata change.
        revisionAccessTimes = [:]
        scheduleRefresh()
    }

    /// Merge native notifications without repeatedly decoding the entire task library.
    func scheduleRefresh(changed: Set<URL>? = nil) {
        guard folderURL != nil else { return }
        if let changed { changedURLs.formUnion(changed.map(\.standardizedFileURL)) }
        else { needsDirectoryScan = true }
        guard refreshWork == nil else { return }
        let generation = refreshGeneration
        refreshWork = Task { [weak self] in
            guard let self else { return }
            while self.refreshGeneration == generation {
                do { try await Task.sleep(for: .milliseconds(300)) }
                catch is CancellationError { return } // The selected folder was detached.
                catch {
                    if self.refreshGeneration == generation {
                        self.errorMessage = error.localizedDescription; self.refreshWork = nil
                    }
                    return
                }
                guard self.refreshGeneration == generation else { return }
                let urls = self.needsDirectoryScan ? nil : self.changedURLs
                self.changedURLs = []; self.needsDirectoryScan = false
                await self.refreshFiles(changed: urls)
                guard !self.changedURLs.isEmpty || self.needsDirectoryScan else { break }
            }
            if self.refreshGeneration == generation { self.refreshWork = nil }
        }
    }

    private func refreshFiles(changed: Set<URL>?) async {
        guard let folder = folderURL, let documents = library.sharedDocuments else { return }
        let generation = refreshGeneration
        var discovered = Set<URL>()
        let folderPrefix = folder.standardizedFileURL.path + "/"
        let resolvedPrefix = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        if changed == nil, let query {
            query.disableUpdates()
            for index in 0..<query.resultCount {
                if let item = query.result(at: index) as? NSMetadataItem,
                   let rawURL = item.value(forAttribute: NSMetadataItemURLKey) as? URL {
                    let logical = UbiquitousPath.logicalURL(for: rawURL)
                    let path = logical.path
                    let resolvedPath = logical.resolvingSymlinksInPath().standardizedFileURL.path
                    if path.hasPrefix(folderPrefix) || resolvedPath.hasPrefix(resolvedPrefix) {
                        discovered.insert(logical)
                    }
                }
            }
            query.enableUpdates()
        }
        if changed == nil { documents.discoveredURLs = discovered.filter { documents.contains($0) }.sorted { $0.path < $1.path } }
        let known = Set(systemFileStates.keys).union(library.entries.compactMap { $0.url?.standardizedFileURL }.filter { documents.contains($0) })
        let pending = Set(documents.pendingURLs)
        let metadataURLs = discovered
        do {
            let (urls, states, revisions) = try await Task.detached(priority: .utility) {
                let access = folder.startAccessingSecurityScopedResource()
                defer { if access { folder.stopAccessingSecurityScopedResource() } }
                let tasks = folder.appendingPathComponent("Tasks", isDirectory: true).standardizedFileURL
                let media = folder.appendingPathComponent("Media", isDirectory: true).standardizedFileURL
                var urls = changed ?? known.union(metadataURLs).union(pending)
                if changed == nil {
                    urls.formUnion(try FileManager.default.contentsOfDirectory(at: tasks, includingPropertiesForKeys: nil))
                    if FileManager.default.fileExists(atPath: media.path) {
                        urls.formUnion(try FileManager.default.contentsOfDirectory(at: media, includingPropertiesForKeys: nil))
                    }
                }
                urls = Set(urls.map(UbiquitousPath.logicalURL(for:)).filter { url in
                    (url.deletingLastPathComponent() == tasks && url.pathExtension == "voxline") ||
                    (url.deletingLastPathComponent() == media && !url.lastPathComponent.contains(".partial."))
                })
                var states: [URL: FileState] = [:]
                var revisions: [URL: DocumentRevision] = [:]
                for url in urls {
                    do {
                        var freshURL = url
                        freshURL.removeAllCachedResourceValues()
                        let state = try Self.state(of: freshURL)
                        states[url] = state
                        if url.pathExtension == "voxline" {
                            let values = try freshURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                            revisions[url] = DocumentRevision(modifiedAt: values.contentModificationDate, byteCount: values.fileSize,
                                isDownloaded: state != .notDownloaded && state != .downloading, hasConflict: state == .conflict)
                        }
                    }
                    catch let error as CocoaError where error.code == .fileReadNoSuchFile { continue }
                    catch { states[url] = .failed(error.localizedDescription) }
                }
                return (urls, states, revisions)
            }.value
            guard refreshGeneration == generation, library.sharedDocuments === documents else { return }
            var updated = systemFileStates
            for url in urls { updated[url] = states[url] }
            if updated != systemFileStates {
                systemFileStates = updated
                rebuildFileStates()
            }
            let existing = Set(library.entries.compactMap { $0.url?.standardizedFileURL })
            let unreadable = Set(library.entries.filter { $0.error != nil }.compactMap { $0.url?.standardizedFileURL })
            let taskChanges = Set(urls.filter { url in
                documents.contains(url) && (changed != nil || revisions[url] != documentRevisions[url] ||
                    unreadable.contains(url) || !existing.contains(url))
            })
            await library.reloadSharedDocuments(at: taskChanges)
            guard refreshGeneration == generation else { return }
            if changed == nil {
                let active = Set(urls)
                documentRevisions = documentRevisions.filter { active.contains($0.key) }
                revisionAccessTimes = revisionAccessTimes.filter { active.contains($0.key) }
            }
            for url in urls where documents.contains(url) {
                documentRevisions[url] = revisions[url]
                revisionAccessTick &+= 1
                revisionAccessTimes[url] = revisionAccessTick
            }
            while documentRevisions.count > 512,
                  let oldestKey = revisionAccessTimes.min(by: { $0.value < $1.value })?.key {
                documentRevisions.removeValue(forKey: oldestKey)
                revisionAccessTimes.removeValue(forKey: oldestKey)
            }
            errorMessage = nil
        } catch {
            if refreshGeneration == generation { errorMessage = error.localizedDescription }
        }
    }

    private func prepareActivation(_ folder: URL, originals: Bool, access: Bool, documents: SharedTaskDocuments) -> SharedFolderPresenter {
        stopObserving()
        if let scopedURL { scopedURL.stopAccessingSecurityScopedResource() }
        scopedURL = access ? folder : nil
        folderURL = folder; isEnabled = true; syncOriginalMedia = originals
        let presenter = makePresenter(for: folder)
        documents.filePresenter = presenter
        documents.onPublicationStateChanged = { [weak self] in self?.rebuildFileStates() }
        return presenter
    }

    private func rollbackActivation(_ folder: URL, access: Bool) {
        if access { folder.stopAccessingSecurityScopedResource() }
        scopedURL = nil
        stopObserving()
        folderURL = nil; isEnabled = false
        rebuildFileStates()
    }

    private func activate(_ folder: URL, originals: Bool) throws {
        let access = folder.startAccessingSecurityScopedResource()
        do {
            let documents = try SharedTaskDocuments(directory: folder.appendingPathComponent("Tasks", isDirectory: true),
                recoveryDirectory: library.tasksDirectory.appendingPathComponent("SyncRecovery", isDirectory: true))
            let presenter = prepareActivation(folder, originals: originals, access: access, documents: documents)
            try library.connectSharedDocuments(documents)
            try startObserving(folder: folder, presenter: presenter)
            let store = mediaStore, resolver = SyncedOriginalResolver(folder: folder, inspector: inspector)
            Task { await store.setCloudOriginalResolver(resolver) }
            rebuildFileStates(); refresh()
        } catch {
            rollbackActivation(folder, access: access)
            try library.connectSharedDocuments(nil)
            throw error
        }
    }

    private func activateAsync(_ folder: URL, originals: Bool, existingDocuments: SharedTaskDocuments? = nil) async throws {
        let access = folder.startAccessingSecurityScopedResource()
        do {
            let documents = if let existingDocuments { existingDocuments } else {
                try await SharedTaskDocuments.open(
                    directory: folder.appendingPathComponent("Tasks", isDirectory: true),
                    recoveryDirectory: library.tasksDirectory.appendingPathComponent("SyncRecovery", isDirectory: true))
            }
            let presenter = prepareActivation(folder, originals: originals, access: access, documents: documents)
            try await library.connectSharedDocumentsAsync(documents)
            try startObserving(folder: folder, presenter: presenter)
            await mediaStore.setCloudOriginalResolver(SyncedOriginalResolver(folder: folder, inspector: inspector))
            rebuildFileStates(); refresh()
        } catch {
            rollbackActivation(folder, access: access)
            try? await library.connectSharedDocumentsAsync(nil)
            throw error
        }
    }

    private func makePresenter(for folder: URL) -> SharedFolderPresenter {
        SharedFolderPresenter(directory: folder) { [weak self] urls in
            Task { @MainActor in self?.scheduleRefresh(changed: urls) }
        }
    }

    private func startObserving(folder: URL, presenter: SharedFolderPresenter) throws {
        self.presenter = presenter
        NSFileCoordinator.addFilePresenter(presenter)
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryAccessibleUbiquitousExternalDocumentsScope]
        let canonicalPrefix = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let rawPrefix = folder.standardizedFileURL.path + "/"
        if canonicalPrefix == rawPrefix {
            query.predicate = NSPredicate(format: "%K BEGINSWITH %@", NSMetadataItemPathKey, canonicalPrefix)
        } else {
            query.predicate = NSPredicate(format: "(%K BEGINSWITH %@) OR (%K BEGINSWITH %@)",
                NSMetadataItemPathKey, canonicalPrefix, NSMetadataItemPathKey, rawPrefix)
        }
        self.query = query
        for name in [NSNotification.Name.NSMetadataQueryDidFinishGathering, NSNotification.Name.NSMetadataQueryDidUpdate] {
            observations.append(NotificationCenter.default.addObserver(forName: name, object: query, queue: .main) { [weak self] notification in
                let keys = [NSMetadataQueryUpdateAddedItemsKey, NSMetadataQueryUpdateChangedItemsKey, NSMetadataQueryUpdateRemovedItemsKey]
                let items = keys.flatMap { notification.userInfo?[$0] as? [NSMetadataItem] ?? [] }
                let urls = Set(items.compactMap { ($0.value(forAttribute: NSMetadataItemURLKey) as? URL).map(UbiquitousPath.logicalURL(for:)) })
                Task { @MainActor in self?.scheduleRefresh(changed: urls.isEmpty ? nil : urls) }
            })
        }
        guard query.start() else { throw SharedDocumentError.missingFolder }
    }

    private func stopObserving() {
        refreshGeneration = UUID()
        refreshWork?.cancel(); refreshWork = nil
        changedURLs = []; needsDirectoryScan = false; documentRevisions = [:]; revisionAccessTimes = [:]
        library.sharedDocuments?.filePresenter = nil
        library.sharedDocuments?.onPublicationStateChanged = nil
        if let presenter { NSFileCoordinator.removeFilePresenter(presenter) }
        presenter = nil
        query?.stop(); query = nil
        for observer in observations { NotificationCenter.default.removeObserver(observer) }
        observations = []
    }

    private func persist(folder: URL, originals: Bool) throws {
        try Self.persistBookmark(folder: folder, originals: originals, storageURL: storageURL)
    }

    private func persistAsync(folder: URL, originals: Bool) async throws {
        let storage = storageURL
        try await Task.detached(priority: .utility) {
            try Self.persistBookmark(folder: folder, originals: originals, storageURL: storage)
        }.value
    }

    nonisolated private static func persistBookmark(folder: URL, originals: Bool, storageURL: URL) throws {
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkCreationOptions = [.minimalBookmark]
        #endif
        let bookmark = try folder.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Stored(folderBookmark: bookmark, syncOriginalMedia: originals)).write(to: storageURL, options: .atomic)
    }

    /// Explicit retry also covers originals whose earlier upload failed.
    public func retryOriginalMediaUpload() async throws {
        guard !isChanging, originalMediaWork == nil else { throw SharedDocumentError.busy }
        guard isEnabled, syncOriginalMedia, let folderURL else { throw SharedDocumentError.missingFolder }
        isChanging = true
        defer { isChanging = false }
        do {
            try await uploadOriginals(library.entries.compactMap(\.task), folder: folderURL,
                skipUnassociatedForeignItems: true, continueOnFailure: true)
            errorMessage = nil
            refresh()
        } catch { errorMessage = error.localizedDescription; throw error }
    }

    private func scheduleOriginalUpload(_ task: ProcessingTask) {
        guard isEnabled, syncOriginalMedia, !isChanging, let folderURL else { return }
        pendingOriginalUploads.append(task)
        if let active = originalMediaWork, !active.task.isCancelled { return }
        let preceding = originalMediaWork?.task
        let id = UUID()
        let work = Task { [weak self] in
            await preceding?.value
            guard let self else { return }
            defer {
                if self.originalMediaWork?.id == id {
                    self.originalMediaWork = nil
                    self.isCopyingOriginalMedia = false
                }
            }
            while !Task.isCancelled, !self.pendingOriginalUploads.isEmpty {
                let next = self.pendingOriginalUploads.removeFirst()
                self.isCopyingOriginalMedia = true
                do {
                    try await self.uploadOriginals([next], folder: folderURL,
                        skipUnassociatedForeignItems: true, continueOnFailure: true)
                    self.refresh()
                } catch is CancellationError {
                    return
                } catch {
                    self.errorMessage = String(localized: "原媒体同步失败：\(error.localizedDescription)", bundle: voxlineLocalizationBundle)
                }
            }
        }
        originalMediaWork = (id, work)
    }

    private func uploadOriginals(_ tasks: [ProcessingTask], folder: URL,
                                 skipUnassociatedForeignItems: Bool = false,
                                 continueOnFailure: Bool = false) async throws {
        let directory = folder.appendingPathComponent("Media", isDirectory: true)
        try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }.value
        var copied: Set<URL> = []
        var firstFailure: (any Error)?
        for item in tasks.flatMap(\.items) {
            try Task.checkCancellation()
            guard let identity = item.media else { continue }
            let target = originalURL(identity, folder: folder)
            guard !copied.contains(target) else { continue }
            do {
                switch UbiquitousPath.presence(of: target) {
                case .placeholder:
                    // Already stored in iCloud as an evicted placeholder; do not force download or duplicate.
                    copied.insert(target)
                    continue
                case .downloaded:
                    let actual = try await inspector.inspect(target).identity(audioTrackID: identity.audioTrackID)
                    guard identity.matchesContent(of: actual) else { throw MediaAccessError.fileChanged }
                    copied.insert(target)
                    continue
                case .missing:
                    break
                }
                guard let source = try await mediaStore.resolve(mediaID: item.id, identity: identity) else {
                    if skipUnassociatedForeignItems { continue }
                    throw MediaAccessError.invalidBookmark
                }
                let access = source.url.startAccessingSecurityScopedResource()
                defer { if access { source.url.stopAccessingSecurityScopedResource() } }
                let actual = try await inspector.inspect(source.url).identity(audioTrackID: identity.audioTrackID)
                guard identity.matchesContent(of: actual) else { throw MediaAccessError.fileChanged }
                try await copyOriginal(source.url, identity: identity, to: target)
                copied.insert(target)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if continueOnFailure {
                    if firstFailure == nil { firstFailure = error }
                    continue
                }
                throw error
            }
        }
        if let firstFailure { throw firstFailure }
    }

    /// Validation precedes publication; a changed source never acquires the expected hash filename.
    private func copyOriginal(_ sourceURL: URL, identity: MediaIdentity, to target: URL) async throws {
        let temporary = target.deletingLastPathComponent().appendingPathComponent("\(UUID()).partial")
            .appendingPathExtension(target.pathExtension)
        let activePresenter = presenter
        do {
            try await Self.runDetachedCoordination {
                try Self.coordinate(presenter: activePresenter) { coordinator, err in
                    var result: Result<Void, any Error>?
                    coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &err) { source in
                        result = Result { try Task.checkCancellation(); try FileManager.default.copyItem(at: source, to: temporary) }
                    }
                    return result
                }
            }
            try Task.checkCancellation()
            let actual = try await inspector.inspect(temporary).identity(audioTrackID: identity.audioTrackID)
            guard identity.matchesContent(of: actual) else { throw MediaAccessError.fileChanged }
            try await Self.runDetachedCoordination {
                try Self.coordinate(presenter: activePresenter) { coordinator, err in
                    var result: Result<Void, any Error>?
                    coordinator.coordinate(writingItemAt: target, options: [], error: &err) { destination in
                        result = Result { try Task.checkCancellation(); try FileManager.default.moveItem(at: temporary, to: destination) }
                    }
                    return result
                }
            }
        } catch {
            let cause = error
            if FileManager.default.fileExists(atPath: temporary.path) {
                do { try FileManager.default.removeItem(at: temporary) }
                catch { throw TaskDeletionError.cleanupFailed(["\(temporary.path)：\(error.localizedDescription)"]) }
            }
            throw cause
        }
    }

    nonisolated private static func coordinate(presenter: SharedFolderPresenter?,
                                             _ body: (NSFileCoordinator, inout NSError?) -> Result<Void, any Error>?) throws {
        var coordinationError: NSError?
        let result = body(NSFileCoordinator(filePresenter: presenter), &coordinationError)
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        try result.get()
    }

    nonisolated private static func runDetachedCoordination(_ operation: @escaping @Sendable () throws -> Void) async throws {
        let task = Task.detached { try operation() }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    public func originalMediaState(for item: TaskMediaItem) -> FileState? {
        guard let folderURL, let identity = item.media else { return nil }
        return fileStates[Self.originalURL(identity, folder: folderURL).standardizedFileURL]
    }

    public func originalMediaURL(for identity: MediaIdentity) throws -> URL {
        guard let folderURL else { throw SharedDocumentError.missingFolder }
        return Self.originalURL(identity, folder: folderURL)
    }

    nonisolated private static func originalURL(_ identity: MediaIdentity, folder: URL) -> URL {
        let ext = (identity.fileName as NSString).pathExtension.lowercased()
        let base = folder.appendingPathComponent("Media", isDirectory: true).appendingPathComponent(identity.fingerprint)
        return ext.isEmpty ? base : base.appendingPathExtension(ext)
    }

    private func originalURL(_ identity: MediaIdentity, folder: URL) -> URL {
        Self.originalURL(identity, folder: folder)
    }

    nonisolated private static func state(of url: URL) throws -> FileState {
        let logical = UbiquitousPath.logicalURL(for: url)
        let inspectedURL: URL
        switch UbiquitousPath.presence(of: logical) {
        case .downloaded:
            inspectedURL = logical
        case .placeholder(let existing):
            inspectedURL = existing
        case .missing:
            throw CocoaError(.fileReadNoSuchFile)
        }
        var fresh = inspectedURL
        fresh.removeAllCachedResourceValues()
        let values = try fresh.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemHasUnresolvedConflictsKey,
            .ubiquitousItemIsDownloadingKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsUploadingKey,
            .ubiquitousItemIsUploadedKey, .ubiquitousItemDownloadingErrorKey, .ubiquitousItemUploadingErrorKey])
        if values.ubiquitousItemHasUnresolvedConflicts == true { return .conflict }
        if let error = values.ubiquitousItemDownloadingError ?? values.ubiquitousItemUploadingError { return .failed(error.localizedDescription) }
        if values.ubiquitousItemIsDownloading == true { return .downloading }
        if UbiquitousPath.isPlaceholder(inspectedURL) { return .notDownloaded }
        if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus != .current { return .notDownloaded }
        if values.ubiquitousItemIsUploading == true { return .uploading }
        if values.ubiquitousItemIsUploaded == true { return .synced }
        if values.ubiquitousItemIsUploaded == false { return .waitingForUpload }
        return .available
    }
}
