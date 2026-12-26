import Foundation
import Observation
import VoxlineCore
import VoxlineMedia

@Observable @MainActor
public final class TaskSyncCoordinator {
    public private(set) var isEnabled = false
    public private(set) var folderURL: URL?
    public private(set) var syncOriginalMedia = false
    private var connectionError: String?
    private var scanError: String?
    public var errorMessage: String? {
        connectionError ?? scanError ?? library.sharedDocuments?.publicationErrors.values.first?.message
    }
    public var recoveryWarnings: [String] { library.sharedDocuments?.recoveryFailures.values.sorted() ?? [] }
    public var skippedTasks: [String] {
        library.entries.compactMap { entry in entry.error.map { entry.title + " — " + $0 } }
    }
    public var needsReconnect = false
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
    private var activeUploadFingerprints: Set<String> = []
    private var originalMediaWork: (id: UUID, task: Task<Void, Never>)?

    public var uploadingOriginalFingerprints: Set<String> {
        var fingerprints = activeUploadFingerprints
        for task in pendingOriginalUploads {
            for item in task.items {
                if let fp = item.media?.fingerprint { fingerprints.insert(fp) }
            }
        }
        if let folderURL {
            let mediaRoot = folderURL.appendingPathComponent("Media", isDirectory: true).standardizedFileURL.path
            for (url, state) in fileStates where state == .uploading || state == .waitingForUpload {
                let standardized = url.standardizedFileURL
                if standardized.deletingLastPathComponent().path == mediaRoot {
                    fingerprints.insert(standardized.deletingPathExtension().lastPathComponent)
                }
            }
        }
        return fingerprints
    }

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

    /// Off-main-actor startup restore that resolves bookmarks and activates sync without stalling launch UI.
    public func restoreAsync() async {
        guard !didRestore, !isChanging, !isEnabled else { return }
        isChanging = true
        defer { isChanging = false }
        didRestore = true
        do { try await reconnect() }
        catch { connectionError = error.localizedDescription }
    }

    private func reconnect() async throws {
        let storage = storageURL
        do {
            guard let resolved = try await Task.detached(priority: .utility, operation: {
                try Self.resolveStoredBookmark(at: storage)
            }).value else { return }
            try await activateAsync(resolved.url, originals: resolved.originals)
            if resolved.stale { try await persistAsync(folder: resolved.url, originals: resolved.originals) }
            connectionError = nil
            needsReconnect = false
        } catch {
            needsReconnect = true
            connectionError = String(localized: "同步恢复失败：\(error.localizedDescription)", bundle: voxlineLocalizationBundle)
            throw error
        }
    }

    private var readableTasks: [ProcessingTask] {
        library.entries.compactMap { $0.failure == nil ? $0.task : nil }
    }

    public func migrationSummary() throws -> MigrationSummary {
        guard library.protectedTaskID == nil else { throw SharedDocumentError.busy }
        var media: [String: Int64] = [:]
        for task in readableTasks {
            for item in task.items {
                if let identity = item.media { media[identity.fingerprint + "." + (identity.fileName as NSString).pathExtension.lowercased()] = identity.byteCount }
            }
        }
        return .init(taskCount: readableTasks.count, mediaCount: media.count, mediaBytes: media.values.reduce(0, +))
    }

    /// Explicit enable migrates complete documents. A collision keeps both existing files intact.
    public func enable(folder: URL, originals: Bool) async throws {
        guard !isChanging, originalMediaWork == nil, library.protectedTaskID == nil else { throw SharedDocumentError.busy }
        isChanging = true
        defer { isChanging = false }
        do {
            if isEnabled {
                try await library.publishSharedCheckpointsAsync()
                guard folder.standardizedFileURL != folderURL?.standardizedFileURL else {
                    scheduleRefresh()
                    return
                }
            }
            try await activateAsync(folder, originals: originals, migrating: readableTasks)
            needsReconnect = false
            connectionError = nil
        } catch { connectionError = error.localizedDescription; throw error }
    }

    public func disableAsync(keepingUnavailableInCloud: Bool = false) async throws {
        guard !isChanging, library.protectedTaskID == nil else { throw SharedDocumentError.busy }
        isChanging = true
        defer { isChanging = false }
        await cancelAndAwaitOriginalMediaUpload()
        try await library.publishSharedCheckpointsAsync()
        let sharedEntries = library.entries.filter { $0.url.map { library.sharedDocuments?.contains($0) == true } == true }
        for entry in sharedEntries {
            guard let task = entry.task, entry.error == nil else {
                if keepingUnavailableInCloud { continue }
                throw SharedDocumentError.downloadRequired
            }
            guard let url = entry.url, let documents = library.sharedDocuments else { throw SharedDocumentError.missingFolder }
            let current = try await documents.readTaskAsync(url, recordSnapshot: false)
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
        await clearSyncState()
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
                try FileManager.default.startDownloadingUbiquitousItem(at: existing)
                throw MediaAccessError.cloudDownloadRequired(identity.fileName)
            case .downloaded:
                let actual = try await inspector.inspect(target).identity(audioTrackID: identity.audioTrackID)
                guard identity.matchesContent(of: actual) else { throw MediaAccessError.fileChanged }
                return target
            }
        }
    }

    private func clearSyncState() async {
        await mediaStore.setCloudOriginalResolver(nil)
        if let scopedURL { scopedURL.stopAccessingSecurityScopedResource() }
        scopedURL = nil; folderURL = nil; isEnabled = false; systemFileStates = [:]; syncOriginalMedia = false
        rebuildFileStates()
        scanError = nil
        needsReconnect = false
        connectionError = nil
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
                try await uploadOriginals(readableTasks, folder: folderURL)
            }
            try await persistAsync(folder: folderURL, originals: enabled)
            syncOriginalMedia = enabled
            connectionError = nil
        } catch { connectionError = error.localizedDescription; throw error }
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

    public func retryPublicationAsync() async throws {
        guard !isChanging else { throw SharedDocumentError.busy }
        if !isEnabled {
            guard needsReconnect else { throw SharedDocumentError.missingFolder }
            isChanging = true
            defer { isChanging = false }
            try await reconnect()
            return
        }
        defer { refresh() }
        try await library.publishSharedCheckpointsAsync()
        connectionError = nil
    }

    public func becameActive() async {
        guard !isChanging else { return }
        if !isEnabled, needsReconnect {
            do { try await retryPublicationAsync() }
            catch { connectionError = error.localizedDescription }
        } else if isEnabled {
            scheduleRefresh()
            if let documents = library.sharedDocuments {
                for url in documents.pendingURLs where documents.publicationErrors[url] != .conflict {
                    guard library.sharedDocuments === documents else { return }
                    do { try await documents.publishCheckpointAsync(at: url) }
                    catch { continue } // Per-document errors remain visible in publicationErrors.
                }
            }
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
        if let changed { changedURLs.formUnion(changed.map(UbiquitousPath.logicalURL(for:))) }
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
                        self.scanError = error.localizedDescription; self.refreshWork = nil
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
            scanError = nil
        } catch {
            if refreshGeneration == generation { scanError = error.localizedDescription }
        }
    }

    private func activateAsync(_ folder: URL, originals: Bool, migrating tasks: [ProcessingTask]? = nil) async throws {
        let access = folder.startAccessingSecurityScopedResource()
        var activated = false
        defer { if access && !activated { folder.stopAccessingSecurityScopedResource() } }
        let documents = try await SharedTaskDocuments.open(
            directory: folder.appendingPathComponent("Tasks", isDirectory: true),
            recoveryDirectory: library.tasksDirectory.appendingPathComponent("SyncRecovery", isDirectory: true))
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryAccessibleUbiquitousExternalDocumentsScope]
        let canonicalPrefix = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let rawPrefix = folder.standardizedFileURL.path + "/"
        query.predicate = NSPredicate(format: "(%K BEGINSWITH %@) OR (%K BEGINSWITH %@)",
            NSMetadataItemPathKey, canonicalPrefix, NSMetadataItemPathKey, rawPrefix)
        guard query.start() else { throw SharedDocumentError.missingFolder }
        defer { if !activated { query.stop() } }
        if let tasks {
            for task in tasks {
                let target = documents.directory.appendingPathComponent(task.id.uuidString).appendingPathExtension("voxline")
                let data = try await Task.detached(priority: .utility) { try TaskDocumentCodec.encode(task) }.value
                if documents.pendingURLs.contains(target.standardizedFileURL) {
                    guard try await documents.readTaskAsync(target) == task else { throw SharedDocumentError.changed }
                    continue
                }
                switch UbiquitousPath.presence(of: target) {
                case .missing:
                    try await documents.writeValidatedAsync(data, to: target)
                case .placeholder:
                    try SharedTaskDocuments.requestDownload(target)
                    throw SharedDocumentError.downloadRequired
                case .downloaded:
                    var expected = task
                    expected.interruptRunningItems()
                    if try await documents.readTaskAsync(target, recordSnapshot: false) != expected {
                        try documents.stageConflict(data, at: target)
                    }
                }
            }
            if originals { try await uploadOriginals(tasks, folder: folder) }
            guard library.protectedTaskID == nil, tasks == readableTasks else { throw SharedDocumentError.changed }
            try await persistAsync(folder: folder, originals: originals)
        }
        let previous = library.sharedDocuments
        do {
            try await library.connectSharedDocumentsAsync(documents)
        } catch {
            if let folderURL { try await persistAsync(folder: folderURL, originals: syncOriginalMedia) }
            else if tasks != nil { try FileManager.default.removeItem(at: storageURL) }
            throw error
        }
        stopObserving()
        previous?.filePresenter = nil
        previous?.onPublicationStateChanged = nil
        if let scopedURL { scopedURL.stopAccessingSecurityScopedResource() }
        scopedURL = access ? folder : nil
        activated = true
        systemFileStates = [:]
        scanError = nil
        folderURL = folder
        isEnabled = true
        syncOriginalMedia = originals
        let generation = refreshGeneration
        let presenter = SharedFolderPresenter(directory: folder) { [weak self] urls in
            Task { @MainActor in
                guard let self, self.refreshGeneration == generation else { return }
                self.scheduleRefresh(changed: urls)
            }
        }
        documents.filePresenter = presenter
        documents.onPublicationStateChanged = { [weak self] in self?.rebuildFileStates() }
        self.presenter = presenter
        NSFileCoordinator.addFilePresenter(presenter)
        self.query = query
        for name in [NSNotification.Name.NSMetadataQueryDidFinishGathering, NSNotification.Name.NSMetadataQueryDidUpdate] {
            observations.append(NotificationCenter.default.addObserver(forName: name, object: query, queue: .main) { [weak self] notification in
                let keys = [NSMetadataQueryUpdateAddedItemsKey, NSMetadataQueryUpdateChangedItemsKey, NSMetadataQueryUpdateRemovedItemsKey]
                let items = keys.flatMap { notification.userInfo?[$0] as? [NSMetadataItem] ?? [] }
                let urls = Set(items.compactMap { ($0.value(forAttribute: NSMetadataItemURLKey) as? URL).map(UbiquitousPath.logicalURL(for:)) })
                Task { @MainActor in
                    guard let self, self.refreshGeneration == generation else { return }
                    self.scheduleRefresh(changed: urls.isEmpty ? nil : urls)
                }
            })
        }
        await mediaStore.setCloudOriginalResolver(SyncedOriginalResolver(folder: folder, inspector: inspector))
        rebuildFileStates()
        refresh()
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
            try await uploadOriginals(library.entries.compactMap(\.task), folder: folderURL, continueOnFailure: true)
            connectionError = nil
            refresh()
        } catch { connectionError = error.localizedDescription; throw error }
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
                    try await self.uploadOriginals([next], folder: folderURL, continueOnFailure: true)
                    self.refresh()
                } catch is CancellationError {
                    return
                } catch {
                    self.connectionError = String(localized: "原媒体同步失败：\(error.localizedDescription)", bundle: voxlineLocalizationBundle)
                }
            }
        }
        originalMediaWork = (id, work)
    }

    private func uploadOriginals(_ tasks: [ProcessingTask], folder: URL,
                                 continueOnFailure: Bool = false) async throws {
        let batchFingerprints = Set(tasks.flatMap(\.items).compactMap { $0.media?.fingerprint })
        activeUploadFingerprints.formUnion(batchFingerprints)
        defer { activeUploadFingerprints.subtract(batchFingerprints) }
        let directory = folder.appendingPathComponent("Media", isDirectory: true)
        try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }.value
        var copied: Set<URL> = []
        var firstFailure: (any Error)?
        for item in tasks.flatMap(\.items) {
            try Task.checkCancellation()
            guard let identity = item.media else { continue }
            let target = Self.originalURL(identity, folder: folder)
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
                // Another device may own this association. A later local copy can still satisfy the same target.
                guard let source = try await mediaStore.resolve(mediaID: item.id, identity: identity) else { continue }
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
            try await Self.coordinateOriginal(activePresenter) { coordinator in
                try coordinator.read(at: sourceURL) {
                    try Task.checkCancellation()
                    try FileManager.default.copyItem(at: $0, to: temporary)
                }
            }
            try Task.checkCancellation()
            let actual = try await inspector.inspect(temporary).identity(audioTrackID: identity.audioTrackID)
            guard identity.matchesContent(of: actual) else { throw MediaAccessError.fileChanged }
            try await Self.coordinateOriginal(activePresenter) { coordinator in
                try coordinator.write(at: target) {
                    try Task.checkCancellation()
                    try FileManager.default.moveItem(at: temporary, to: $0)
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

    @concurrent private static func coordinateOriginal(_ presenter: SharedFolderPresenter?,
        _ operation: @Sendable (NSFileCoordinator) throws -> Void) async throws {
        try Task.checkCancellation()
        try operation(NSFileCoordinator(filePresenter: presenter))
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
