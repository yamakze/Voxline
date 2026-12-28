import Foundation
import Observation
import VoxlineCore
import VoxlineMedia

// Sync uses a user-selected shared folder instead of a native iCloud Ubiquity Container so sideloaded iOS builds work without paid-team entitlements.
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
    public private(set) var needsReconnect = false
    // TODO: Keep cross-device proofreading handoff separate from task documents.
    @ObservationIgnored public var onPreferenceRefresh: ((URL?, UUID?) -> Void)?
    public private(set) var isChanging = false
    private var enablingOriginalMedia = false
    private let originals: OriginalMediaSync
    public var isCopyingOriginalMedia: Bool { originals.work != nil }
    public var originalProgress: Double { originals.progress }
    public var originalFailures: [String] { originals.failures.values.sorted() }
    public var missingOriginals: [String] { originals.unavailable.values.sorted() }
    private var systemFileStates: [URL: FileState] = [:]
    public private(set) var fileStates: [URL: FileState] = [:]

    private func rebuildFileStates() {
        var states = systemFileStates
        if let documents = library.sharedDocuments {
            for entry in library.entries {
                guard let url = entry.url?.standardizedFileURL, documents.contains(url),
                      case .unreadable(let message) = entry.failure, states[url] != .conflict else { continue }
                states[url] = .failed(message)
            }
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
        let repositoryID: UUID?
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
    // Immutable Foundation resource identifiers are read on the I/O task and compared on the main actor.
    private struct FileStamp: Equatable, @unchecked Sendable {
        let file: any NSObjectProtocol
        let generation: any NSObjectProtocol
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.file.isEqual(rhs.file) && lhs.generation.isEqual(rhs.generation)
        }
    }
    private struct DocumentRevision: Equatable, Sendable {
        let stamp: FileStamp?
        let modifiedAt: Date?
        let byteCount: Int?
        let isDownloaded: Bool
        let hasConflict: Bool
    }
    @ObservationIgnored private var documentRevisions: [URL: DocumentRevision] = [:]
    private var downloadProgress: [URL: Double] = [:]
    @ObservationIgnored private var refreshWork: Task<Void, Never>?
    @ObservationIgnored private var changedURLs = Set<URL>()
    @ObservationIgnored private var needsDirectoryScan = false
    @ObservationIgnored private var refreshGeneration = UUID()
    private var didRestore = false
    @ObservationIgnored private var identity: (any NSObjectProtocol)?
    public var uploadingOriginalFingerprints: Set<String> {
        var fingerprints = originals.fingerprints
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
        originals = OriginalMediaSync(mediaStore: mediaStore, inspector: inspector)
        originals.onCopied = { [weak self] url in self?.scheduleRefresh(changed: [url]) }
        library.onMediaSourcesSaved = { [weak self] task in self?.scheduleOriginalUpload(task) }
    }

    nonisolated private static func resolveStoredBookmark(at storageURL: URL) throws -> (url: URL, originals: Bool, stale: Bool, repository: UUID?)? {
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
        return (url, stored.syncOriginalMedia, stale, stored.repositoryID)
    }

    /// Off-main-actor startup restore that resolves bookmarks and activates sync without stalling launch UI.
    public func restoreAsync() async {
        guard !didRestore, !isChanging, !isEnabled else { return }
        isChanging = true
        defer { isChanging = false }
        didRestore = true
        do { try await reconnect() }
        catch { return } // reconnect records the failure for the settings view.
    }

    private func reconnect() async throws {
        let storage = storageURL
        do {
            guard let resolved = try await Task.detached(priority: .utility, operation: {
                try Self.resolveStoredBookmark(at: storage)
            }).value else {
                if needsReconnect { throw SharedDocumentError.missingFolder }
                return
            }
            try await activateAsync(resolved.url, originals: resolved.originals, expectedRepository: resolved.repository)
            if resolved.stale || resolved.repository == nil { try await persistAsync(folder: resolved.url, originals: resolved.originals) }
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
        guard !isChanging, !isCopyingOriginalMedia, library.protectedTaskID == nil else { throw SharedDocumentError.busy }
        isChanging = true
        defer { isChanging = false }
        do {
            try await library.flushPendingWrites()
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
        } catch is CancellationError { throw CancellationError() }
        catch { connectionError = error.localizedDescription; throw error }
    }

    public func disableAsync(keepingUnavailableInCloud: Bool = false) async throws {
        guard !isChanging, library.protectedTaskID == nil else { throw SharedDocumentError.busy }
        isChanging = true
        defer { isChanging = false }
        await cancelAndAwaitOriginalMediaUpload()
        try await library.flushAndPublish()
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
        let currentShared = library.entries.filter { $0.url.map { library.sharedDocuments?.contains($0) == true } == true }
        guard library.protectedTaskID == nil,
              library.sharedDocuments?.pendingURLs.isEmpty != false,
              currentShared == sharedEntries else {
            throw SharedDocumentError.changed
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
            let target = OriginalMediaSync.originalURL(identity, folder: folder)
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
        onPreferenceRefresh?(nil, nil)
        await mediaStore.setCloudOriginalResolver(nil)
        if let scopedURL { scopedURL.stopAccessingSecurityScopedResource() }
        identity = nil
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
        guard !isChanging, !enablingOriginalMedia, library.protectedTaskID == nil else { throw SharedDocumentError.busy }
        guard let folderURL, isEnabled else { throw SharedDocumentError.missingFolder }
        if enabled && isCopyingOriginalMedia { throw SharedDocumentError.busy }
        if !enabled {
            isChanging = true
            defer { isChanging = false }
            await cancelAndAwaitOriginalMediaUpload()
            do {
                try await persistAsync(folder: folderURL, originals: false)
                syncOriginalMedia = false
                connectionError = nil
            } catch { connectionError = error.localizedDescription; throw error }
            return
        }
        enablingOriginalMedia = true
        defer { enablingOriginalMedia = false }
        do {
            try await originals.enqueue(readableTasks, folder: folderURL, presenter: presenter).value
            guard !isChanging, isEnabled, self.folderURL == folderURL, library.protectedTaskID == nil else {
                throw SharedDocumentError.busy
            }
            isChanging = true
            defer { isChanging = false }
            try await persistAsync(folder: folderURL, originals: true)
            syncOriginalMedia = true
            connectionError = nil
        } catch is CancellationError { throw CancellationError() }
        catch { connectionError = error.localizedDescription; throw error }
    }

    public func cancelOriginalMediaUpload() { originals.cancel() }

    private func cancelAndAwaitOriginalMediaUpload() async {
        originals.cancel()
        if let work = originals.work {
            do { try await work.value }
            catch is CancellationError { /* Requested by the user. */ }
            catch { connectionError = error.localizedDescription }
        }
        originals.clearIssues()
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
        if let identity, !identity.isEqual(FileManager.default.ubiquityIdentityToken) {
            isChanging = true
            defer { isChanging = false }
            stopObserving()
            onPreferenceRefresh?(nil, nil)
            await cancelAndAwaitOriginalMediaUpload()
            do {
                try await library.connectSharedDocumentsAsync(nil)
                await clearSyncState()
                connectionError = String(localized: "iCloud 账户已更改，同步已暂停。请重新选择文件夹。", bundle: voxlineLocalizationBundle)
            } catch { connectionError = error.localizedDescription }
            return
        }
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
        if changed == nil || changed?.contains(where: { ["Glossaries", "Proofreading"].contains($0.deletingLastPathComponent().lastPathComponent) }) == true {
            onPreferenceRefresh?(folder, documents.repositoryIdentity)
        }
        var discovered = Set<URL>()
        if changed == nil, let query {
            query.disableUpdates()
            for index in 0..<query.resultCount {
                if let item = query.result(at: index) as? NSMetadataItem,
                   let rawURL = item.value(forAttribute: NSMetadataItemURLKey) as? URL {
                    let logical = UbiquitousPath.logicalURL(for: rawURL)
                    discovered.insert(logical)
                    if let percent = item.value(forAttribute: NSMetadataUbiquitousItemPercentDownloadedKey) as? NSNumber {
                        downloadProgress[logical] = percent.doubleValue / 100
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
                            let values = try freshURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey,
                                                                                .fileResourceIdentifierKey, .generationIdentifierKey])
                            let stamp: FileStamp?
                            if let file = values.fileResourceIdentifier, let generation = values.generationIdentifier {
                                stamp = FileStamp(file: file, generation: generation)
                            } else { stamp = nil }
                            revisions[url] = DocumentRevision(stamp: stamp, modifiedAt: values.contentModificationDate, byteCount: values.fileSize,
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
            if updated != systemFileStates { systemFileStates = updated }
            let existing = Set(library.entries.compactMap { $0.url?.standardizedFileURL })
            let unreadable = Set(library.entries.filter { $0.error != nil }.compactMap { $0.url?.standardizedFileURL })
            let taskChanges = Set(urls.filter { url in
                documents.contains(url) && (changed != nil || revisions[url] != documentRevisions[url] ||
                    unreadable.contains(url) || !existing.contains(url))
            })
            await library.reloadSharedDocuments(at: taskChanges)
            guard refreshGeneration == generation else { return }
            rebuildFileStates()
            // Keep only revisions for files still present, without evicting a large library on every scan.
            if changed == nil { documentRevisions = revisions }
            else { for url in urls where documents.contains(url) { documentRevisions[url] = revisions[url] } }
            downloadProgress = downloadProgress.filter { systemFileStates[$0.key] == .downloading }
            scanError = nil
        } catch {
            if refreshGeneration == generation { scanError = error.localizedDescription }
        }
    }

    private func activateAsync(_ folder: URL, originals: Bool, migrating tasks: [ProcessingTask]? = nil, expectedRepository: UUID? = nil) async throws {
        let access = folder.startAccessingSecurityScopedResource()
        var activated = false
        defer { if access && !activated { folder.stopAccessingSecurityScopedResource() } }
        let documents = try await SharedTaskDocuments.open(
            directory: folder.appendingPathComponent("Tasks", isDirectory: true),
            recoveryDirectory: library.tasksDirectory.appendingPathComponent("SyncRecovery", isDirectory: true), expectedRepository: expectedRepository)
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryAccessibleUbiquitousExternalDocumentsScope]
        let canonicalPrefix = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let rawPrefix = folder.standardizedFileURL.path + "/"
        query.predicate = NSPredicate(format: "(%K BEGINSWITH %@) OR (%K BEGINSWITH %@)",
            NSMetadataItemPathKey, canonicalPrefix, NSMetadataItemPathKey, rawPrefix)
        guard query.start() else { throw SharedDocumentError.missingFolder }
        defer { if !activated { query.stop() } }
        var conflicts: [(URL, Data)] = []
        if let tasks {
            var uploads: [(URL, Data)] = []
            for task in tasks {
                let target = documents.directory.appendingPathComponent(task.id.uuidString).appendingPathExtension("voxline")
                let data = try await Task.detached(priority: .utility) { try TaskDocumentCodec.encode(task) }.value
                if documents.pendingURLs.contains(target.standardizedFileURL) {
                    guard try await documents.readTaskAsync(target) == task else { throw SharedDocumentError.changed }
                    continue
                }
                switch UbiquitousPath.presence(of: target) {
                case .missing:
                    uploads.append((target, data))
                case .placeholder:
                    try SharedTaskDocuments.requestDownload(target)
                    throw SharedDocumentError.downloadRequired
                case .downloaded:
                    var expected = task
                    expected.interruptRunningItems()
                    if try await documents.readTaskAsync(target, recordSnapshot: false) != expected {
                        conflicts.append((target, data))
                    }
                }
            }
            if originals {
                guard !isCopyingOriginalMedia else { throw SharedDocumentError.busy }
                try await self.originals.enqueue(tasks, folder: folder, presenter: nil).value
            }
            guard library.protectedTaskID == nil, tasks == readableTasks else { throw SharedDocumentError.changed }
            for (target, data) in uploads {
                try await documents.writeValidatedAsync(data, to: target)
            }
        }
        let previous = library.sharedDocuments
        var stagedConflicts: [URL] = []
        var persisted = false
        do {
            for (target, data) in conflicts {
                try documents.stageConflict(data, at: target)
                stagedConflicts.append(target)
            }
            if tasks != nil {
                try await persistAsync(folder: folder, originals: originals, repository: documents.repositoryIdentity)
                persisted = true
            }
            try await library.connectSharedDocumentsAsync(documents)
        } catch {
            for target in stagedConflicts { try documents.discardCheckpoint(at: target) }
            if persisted {
                if let folderURL { try await persistAsync(folder: folderURL, originals: syncOriginalMedia) }
                else if FileManager.default.fileExists(atPath: storageURL.path) {
                    try FileManager.default.removeItem(at: storageURL)
                }
            }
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
        identity = FileManager.default.ubiquityIdentityToken
        if !originals { self.originals.clearIssues() }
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
                let progress = items.compactMap { item -> (URL, Double)? in
                    guard let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL,
                          let percent = item.value(forAttribute: NSMetadataUbiquitousItemPercentDownloadedKey) as? NSNumber else { return nil }
                    return (UbiquitousPath.logicalURL(for: url), percent.doubleValue / 100)
                }
                Task { @MainActor in
                    guard let self, self.refreshGeneration == generation else { return }
                    for (url, fraction) in progress { self.downloadProgress[url] = fraction }
                    self.scheduleRefresh(changed: urls.isEmpty ? nil : urls)
                }
            })
        }
        onPreferenceRefresh?(folder, documents.repositoryIdentity)
        await mediaStore.setCloudOriginalResolver(SyncedOriginalResolver(folder: folder, inspector: inspector))
        rebuildFileStates()
        refresh()
    }

    private func stopObserving() {
        refreshGeneration = UUID()
        refreshWork?.cancel(); refreshWork = nil
        changedURLs = []; needsDirectoryScan = false; documentRevisions = [:]; downloadProgress = [:]
        library.sharedDocuments?.filePresenter = nil
        library.sharedDocuments?.onPublicationStateChanged = nil
        if let presenter { NSFileCoordinator.removeFilePresenter(presenter) }
        presenter = nil
        query?.stop(); query = nil
        for observer in observations { NotificationCenter.default.removeObserver(observer) }
        observations = []
    }

    private func persistAsync(folder: URL, originals: Bool, repository: UUID? = nil) async throws {
        let id = repository ?? library.sharedDocuments?.repositoryIdentity
        let storage = storageURL
        try await Task.detached(priority: .utility) {
            try Self.persistBookmark(folder: folder, originals: originals, repository: id, storageURL: storage)
        }.value
    }

    nonisolated private static func persistBookmark(folder: URL, originals: Bool, repository: UUID?, storageURL: URL) throws {
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkCreationOptions = [.minimalBookmark]
        #endif
        let bookmark = try folder.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Stored(folderBookmark: bookmark, repositoryID: repository, syncOriginalMedia: originals)).write(to: storageURL, options: .atomic)
    }

    /// Explicit retry also covers originals whose earlier upload failed.
    public func retryOriginalMediaUpload() async throws {
        guard !isChanging, !isCopyingOriginalMedia else { throw SharedDocumentError.busy }
        guard isEnabled, syncOriginalMedia, let folderURL else { throw SharedDocumentError.missingFolder }
        try await originals.enqueue(readableTasks, folder: folderURL, presenter: presenter, retry: true).value
    }

    private func scheduleOriginalUpload(_ task: ProcessingTask) {
        guard isEnabled, syncOriginalMedia || enablingOriginalMedia, !isChanging, let folderURL else { return }
        originals.enqueue([task], folder: folderURL, presenter: presenter)
    }

    public var downloadedOriginals: [MediaIdentity] {
        var seen = Set<URL>()
        guard let folderURL else { return [] }
        return library.entries.flatMap { $0.task?.items ?? [] }.compactMap { item in
            guard let media = item.media else { return nil }
            let url = OriginalMediaSync.originalURL(media, folder: folderURL).standardizedFileURL
            guard fileStates[url] == .synced, seen.insert(url).inserted else { return nil }
            return media
        }
    }

    public func evictOriginal(_ identity: MediaIdentity) async throws {
        let url = try originalMediaURL(for: identity).standardizedFileURL
        guard !isChanging, library.protectedTaskID == nil, !uploadingOriginalFingerprints.contains(identity.fingerprint),
              !ManagedMediaStore.shared.isCloudOriginalActive(url) else { throw SharedDocumentError.busy }
        guard downloadedOriginals.contains(identity) else { throw SharedDocumentError.changed }
        try await Task.detached(priority: .utility) {
            guard try Self.state(of: url) == .synced, !ManagedMediaStore.shared.isCloudOriginalActive(url) else {
                throw SharedDocumentError.changed
            }
            try FileManager.default.evictUbiquitousItem(at: url)
        }.value
        scheduleRefresh(changed: [url])
    }

    public func downloadFraction(for identity: MediaIdentity) -> Double? {
        guard let folderURL else { return nil }
        return downloadProgress[OriginalMediaSync.originalURL(identity, folder: folderURL).standardizedFileURL]
    }

    public func originalMediaState(for item: TaskMediaItem) -> FileState? {
        guard let folderURL, let identity = item.media else { return nil }
        return fileStates[OriginalMediaSync.originalURL(identity, folder: folderURL).standardizedFileURL]
    }

    public func originalMediaURL(for identity: MediaIdentity) throws -> URL {
        guard let folderURL else { throw SharedDocumentError.missingFolder }
        return OriginalMediaSync.originalURL(identity, folder: folderURL)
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
