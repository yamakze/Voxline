import Foundation
import VoxlineCore
import os

public extension Notification.Name {
    static let localMediaAssociationsDidChange = Notification.Name("dev.voxline.media.localAssociationsDidChange")
}

/// Scoped RAII lease keeping an in-use managed media container protected from storage cleanup.
public final class ManagedMediaLease: Sendable {
    private let container: URL
    private let releaseAction: @Sendable (URL) -> Void
    private let released = OSAllocatedUnfairLock(initialState: false)

    fileprivate init(container: URL, releaseAction: @escaping @Sendable (URL) -> Void) {
        self.container = container
        self.releaseAction = releaseAction
    }

    public func release() {
        let shouldRelease = released.withLock { alreadyReleased -> Bool in
            guard !alreadyReleased else { return false }
            alreadyReleased = true
            return true
        }
        if shouldRelease { releaseAction(container) }
    }

    deinit { release() }
}

private final class ManagedMediaLeaseTable: Sendable {
    private let counts = OSAllocatedUnfairLock(initialState: [URL: Int]())

    func acquire(container: URL) -> ManagedMediaLease {
        let key = container.standardizedFileURL
        counts.withLock { $0[key, default: 0] += 1 }
        return ManagedMediaLease(container: key) { [weak self] url in
            self?.counts.withLock { table in
                guard let current = table[url] else { return }
                if current <= 1 { table.removeValue(forKey: url) }
                else { table[url] = current - 1 }
            }
        }
    }

    func activeContainers() -> Set<URL> {
        counts.withLock { Set($0.keys) }
    }

    func isActive(_ container: URL) -> Bool {
        let key = container.standardizedFileURL
        return counts.withLock { ($0[key] ?? 0) > 0 }
    }
}

/// Only UUID containers created under ImportedMedia belong to the app.
public struct ManagedMediaStore: Sendable {
    public static let shared = ManagedMediaStore()
    public let rootURL: URL
    private let leases = ManagedMediaLeaseTable()

    public init(applicationSupport: URL = .applicationSupportDirectory) {
        rootURL = applicationSupport.appending(path: "Voxline/ImportedMedia", directoryHint: .isDirectory)
    }

    public func createLeasedContainer() throws -> (url: URL, lease: ManagedMediaLease) {
        let container = rootURL.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let lease = leases.acquire(container: container)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        return (container, lease)
    }

    public func container(of url: URL) -> URL? {
        let standardized = url.standardizedFileURL
        let rootPath = rootURL.standardizedFileURL.path
        // Accept either the UUID container directory itself or a direct file inside it.
        if UUID(uuidString: standardized.lastPathComponent) != nil,
           standardized.deletingLastPathComponent().path == rootPath {
            return standardized
        }
        let folder = standardized.deletingLastPathComponent()
        guard UUID(uuidString: folder.lastPathComponent) != nil,
              folder.deletingLastPathComponent().path == rootPath else { return nil }
        return folder
    }

    public func acquireLease(for url: URL) -> ManagedMediaLease? {
        guard let folder = container(of: url) else { return nil }
        return leases.acquire(container: folder)
    }

    public func acquireLease(for bookmark: ResolvedMediaBookmark) -> ManagedMediaLease? {
        bookmark.isCloudOriginal ? leases.acquire(container: bookmark.url) : acquireLease(for: bookmark.url)
    }

    public func isCloudOriginalActive(_ url: URL) -> Bool { leases.isActive(url) }

    public func activeContainers() -> Set<URL> {
        leases.activeContainers()
    }

    public func isContainerActive(_ container: URL) -> Bool {
        guard let folder = self.container(of: container) else { return false }
        return leases.isActive(folder)
    }

    public func discard(_ urls: some Sequence<URL>) {
        for url in urls {
            guard let folder = container(of: url) else { continue }
            do { try FileManager.default.removeItem(at: folder) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
            catch { Logger().error("Cannot discard temporary media: \(error.localizedDescription)") }
        }
    }
}

public struct ResolvedMediaBookmark: Sendable {
    public let url: URL
    public let isStale: Bool
    public let isCloudOriginal: Bool

    public init(url: URL, isStale: Bool, isCloudOriginal: Bool = false) {
        self.url = url
        self.isStale = isStale
        self.isCloudOriginal = isCloudOriginal
    }
}

public struct LocalAssociationRecord: Sendable, Equatable {
    public let recordURL: URL
    public let mediaID: UUID
    public let identity: MediaIdentity
    public let resolvedURL: URL?
    public let managedContainer: URL?
    public let isMissingFile: Bool

    public init(recordURL: URL, mediaID: UUID, identity: MediaIdentity,
                resolvedURL: URL?, managedContainer: URL?, isMissingFile: Bool) {
        self.recordURL = recordURL
        self.mediaID = mediaID
        self.identity = identity
        self.resolvedURL = resolvedURL
        self.managedContainer = managedContainer
        self.isMissingFile = isMissingFile
    }
}

public struct LocalAssociationSnapshot: Sendable {
    public let records: [LocalAssociationRecord]
    public let warnings: [String]
}

public struct ManagedContainerRemovalResult: Sendable {
    public let removedContainer: Bool
    public let removedAssociationCount: Int
    public let fileFailure: String?
    public let associationFailures: [String]
}

/// Optional fallback provider registered by the sync coordinator to resolve synced original media.
public protocol CloudOriginalMediaResolver: Sendable {
    func resolveOriginal(for identity: MediaIdentity) async throws -> URL?
}

/// Device-local access records associate media with files on this device.
public actor LocalMediaStore {
    public static let directoryPath = "Voxline/MediaAssociations"
    public static let shared = LocalMediaStore()
    private let directory: URL?
    private let managedMedia: ManagedMediaStore
    private var cloudResolver: (any CloudOriginalMediaResolver)?

    public init(directory: URL? = nil, managedMedia: ManagedMediaStore = .shared) {
        self.directory = directory
        self.managedMedia = managedMedia
    }

    public func setCloudOriginalResolver(_ resolver: (any CloudOriginalMediaResolver)?) {
        cloudResolver = resolver
    }

    public func save(mediaID: UUID, identity: MediaIdentity, url: URL) throws {
        try identity.validate()
        let accessStarted = url.startAccessingSecurityScopedResource()
        defer { if accessStarted { url.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
        #else
        let options: URL.BookmarkCreationOptions = [.minimalBookmark]
        #endif
        let bookmark = try url.bookmarkData(options: options,
                                            includingResourceValuesForKeys: nil, relativeTo: nil)
        let record = MediaBookmarkRecord(formatVersion: 1, mediaID: mediaID, identity: identity, bookmark: bookmark)
        let target = try scopedRecordURL(mediaID: mediaID, identity: identity)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: target, options: .atomic)
    }

    /// Replace the scoped record only for the duration of the document commit.
    /// A failed save must leave the previous association usable.
    public func relink(mediaID: UUID, identity: MediaIdentity, url: URL,
                       commit: @MainActor @Sendable () throws -> Void) async throws {
        let record = try scopedRecordURL(mediaID: mediaID, identity: identity)
        let previous = FileManager.default.fileExists(atPath: record.path) ? try Data(contentsOf: record) : nil
        try save(mediaID: mediaID, identity: identity, url: url)
        do { try await commit() }
        catch {
            do {
                if let previous { try previous.write(to: record, options: .atomic) }
                else { try FileManager.default.removeItem(at: record) }
            } catch {
                Logger().error("Cannot roll back media bookmark: \(error.localizedDescription)")
            }
            throw error
        }
        if let previous {
            do {
                let old = try JSONDecoder().decode(MediaBookmarkRecord.self, from: previous)
                var stale = false
                let replaced = try URL(resolvingBookmarkData: old.bookmark, options: Self.bookmarkOptions,
                                       relativeTo: nil, bookmarkDataIsStale: &stale)
                if managedMedia.container(of: replaced) != nil {
                    let associationsDir = try baseDirectory()
                    for failure in Self.removeAssociations(ids: [], associationsDirectory: associationsDir,
                                                           managedMedia: managedMedia, replaced: replaced) {
                        Logger().error("Cannot reclaim replaced media: \(failure)")
                    }
                }
            } catch { Logger().error("Cannot inspect replaced bookmark: \(error.localizedDescription)") }
        }
    }

    public func resolve(mediaID: UUID, identity: MediaIdentity) async throws -> ResolvedMediaBookmark? {
        if let local = try resolveLocal(mediaID: mediaID, identity: identity) {
            return local
        }
        if let cloudURL = try await cloudResolver?.resolveOriginal(for: identity) {
            return ResolvedMediaBookmark(url: cloudURL, isStale: false, isCloudOriginal: true)
        }
        return nil
    }

    private func resolveLocal(mediaID: UUID, identity: MediaIdentity) throws -> ResolvedMediaBookmark? {
        let scopedURL = try scopedRecordURL(mediaID: mediaID, identity: identity)
        let data: Data
        do { data = try Data(contentsOf: scopedURL) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        let record = try JSONDecoder().decode(MediaBookmarkRecord.self, from: data)
        try record.identity.validate()
        guard record.formatVersion == 1, record.mediaID == mediaID, !record.bookmark.isEmpty else {
            throw MediaAccessError.invalidBookmark
        }
        guard record.identity.matchesContent(of: identity) else {
            throw MediaAccessError.invalidBookmark
        }
        var stale = false
        let url: URL
        do {
            url = try URL(resolvingBookmarkData: record.bookmark, options: Self.bookmarkOptions,
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            throw MediaAccessError.missingFile(identity.fileName)
        } catch {
            throw MediaAccessError.invalidBookmark
        }
        return ResolvedMediaBookmark(url: url, isStale: stale, isCloudOriginal: false)
    }

    #if os(macOS)
    private static let bookmarkOptions: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
    #else
    private static let bookmarkOptions: URL.BookmarkResolutionOptions = [.withoutUI]
    #endif

    private func baseDirectory() throws -> URL {
        if let directory { return directory }
        return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                           appropriateFor: nil, create: true)
            .appendingPathComponent(Self.directoryPath, isDirectory: true)
    }

    private static func inspectBookmark(_ bookmark: Data, store: ManagedMediaStore) throws -> URL {
        var stale = false
        do {
            return try URL(resolvingBookmarkData: bookmark, options: bookmarkOptions,
                           relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch let error as CocoaError where error.code == .fileReadCorruptFile {
            #if os(macOS)
            // A missing external file can fail scoped resolution with Cocoa 259.
            // Only use an unscoped lookup to confirm absence, never to access the media.
            let values = NSURL.resourceValues(forKeys: [.pathKey, .volumeURLKey], fromBookmarkData: bookmark)
            if let path = values?[.pathKey] as? String, path.hasPrefix("/"),
               store.container(of: URL(fileURLWithPath: path)) == nil,
               let volume = values?[.volumeURLKey] as? URL,
               FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil)?
                   .contains(where: { $0.standardizedFileURL.path == volume.standardizedFileURL.path }) == true {
                _ = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                            relativeTo: nil, bookmarkDataIsStale: &stale)
            }
            #endif
            throw MediaAccessError.invalidBookmark
        }
    }

    /// Read-only inspection of device-local association records. Never touches cloud original fallback.
    public static func inspectAssociations(applicationSupport: URL,
                                           managedMedia: ManagedMediaStore? = nil) throws -> LocalAssociationSnapshot {
        let directory = applicationSupport.appending(path: directoryPath, directoryHint: .isDirectory)
        let store = managedMedia ?? ManagedMediaStore(applicationSupport: applicationSupport)
        var records: [LocalAssociationRecord] = []
        var warnings: [String] = []
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return LocalAssociationSnapshot(records: [], warnings: [])
        } catch {
            return LocalAssociationSnapshot(records: [], warnings: ["\(directory.path)：\(error.localizedDescription)"])
        }
        for file in files where scopedMediaID(of: file) != nil {
            try Task.checkCancellation()
            do {
                let record = try JSONDecoder().decode(MediaBookmarkRecord.self, from: Data(contentsOf: file))
                try record.identity.validate()
                guard record.formatVersion == 1, !record.bookmark.isEmpty else {
                    warnings.append("\(record.identity.fileName)：\(MediaAccessError.invalidBookmark.localizedDescription)")
                    continue
                }
                do {
                    let resolved = try inspectBookmark(record.bookmark, store: store)
                    let access = resolved.startAccessingSecurityScopedResource()
                    defer { if access { resolved.stopAccessingSecurityScopedResource() } }
                    let isMissing: Bool
                    do {
                        isMissing = try !resolved.checkResourceIsReachable()
                    } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                        isMissing = true
                    } catch {
                        warnings.append("\(record.identity.fileName)：\(error.localizedDescription)")
                        continue
                    }
                    let container = store.container(of: resolved)
                    records.append(LocalAssociationRecord(
                        recordURL: file, mediaID: record.mediaID, identity: record.identity,
                        resolvedURL: resolved, managedContainer: container, isMissingFile: isMissing
                    ))
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                    records.append(LocalAssociationRecord(
                        recordURL: file, mediaID: record.mediaID, identity: record.identity,
                        resolvedURL: nil, managedContainer: nil, isMissingFile: true
                    ))
                } catch {
                    warnings.append("\(record.identity.fileName)：\(error.localizedDescription)")
                }
            } catch {
                warnings.append("\(file.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        return LocalAssociationSnapshot(records: records, warnings: warnings)
    }

    /// Removes one verified managed container first; only after the files are removed are its exact bookmark records deleted.
    /// If container deletion fails, all bookmarks remain intact so no orphaned live file is ever left behind.
    public static func removeManagedContainer(_ container: URL, associationRecords: [URL],
                                              applicationSupport: URL,
                                              managedMedia: ManagedMediaStore) -> ManagedContainerRemovalResult {
        guard let verifiedContainer = managedMedia.container(of: container),
              verifiedContainer.standardizedFileURL == container.standardizedFileURL else {
            return ManagedContainerRemovalResult(
                removedContainer: false, removedAssociationCount: 0,
                fileFailure: String(localized: "目标路径不在受管本地媒体目录内。", bundle: voxlineLocalizationBundle),
                associationFailures: []
            )
        }
        if let values = try? verifiedContainer.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
            return ManagedContainerRemovalResult(
                removedContainer: false, removedAssociationCount: 0,
                fileFailure: String(localized: "已跳过符号链接目录。", bundle: voxlineLocalizationBundle),
                associationFailures: []
            )
        }
        guard !managedMedia.isContainerActive(verifiedContainer) else {
            return ManagedContainerRemovalResult(
                removedContainer: false, removedAssociationCount: 0,
                fileFailure: String(localized: "媒体正在使用中，无法移除。", bundle: voxlineLocalizationBundle),
                associationFailures: []
            )
        }
        do {
            try FileManager.default.removeItem(at: verifiedContainer)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Already absent; continue cleaning stale associations pointing to it.
        } catch {
            return ManagedContainerRemovalResult(
                removedContainer: false, removedAssociationCount: 0,
                fileFailure: "\(verifiedContainer.lastPathComponent)：\(error.localizedDescription)",
                associationFailures: []
            )
        }
        let outcome = removeOrphanedAssociations(associationRecords, applicationSupport: applicationSupport)
        return ManagedContainerRemovalResult(
            removedContainer: true,
            removedAssociationCount: outcome.removed.count,
            fileFailure: nil,
            associationFailures: outcome.failures
        )
    }

    public static func removeOrphanedAssociations(_ recordURLs: [URL], applicationSupport: URL) -> (removed: Set<URL>, failures: [String]) {
        let basePath = applicationSupport.appending(path: directoryPath, directoryHint: .isDirectory).standardizedFileURL.path
        var removed = Set<URL>()
        var failures: [String] = []
        for url in recordURLs {
            let standardized = url.standardizedFileURL
            guard standardized.pathExtension == "json",
                  standardized.deletingLastPathComponent().path == basePath else {
                failures.append("\(url.lastPathComponent)：\(MediaAccessError.invalidBookmark.localizedDescription)")
                continue
            }
            do {
                try FileManager.default.removeItem(at: standardized)
                removed.insert(standardized)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                continue
            } catch {
                failures.append("\(standardized.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        return (removed, failures)
    }

    /// Scan once. Failed resolution of a surviving bookmark must not authorize deleting its media.
    public static func removeAssociations(ids: Set<UUID>, applicationSupport: URL, retaining items: [TaskMediaItem] = [], replaced: URL? = nil) -> [String] {
        removeAssociations(ids: ids, associationsDirectory: applicationSupport.appending(path: directoryPath),
                           managedMedia: ManagedMediaStore(applicationSupport: applicationSupport),
                           retaining: items, replaced: replaced)
    }

    static func removeAssociations(ids: Set<UUID>, associationsDirectory directory: URL,
                                   managedMedia store: ManagedMediaStore,
                                   retaining items: [TaskMediaItem] = [], replaced: URL? = nil) -> [String] {
        let keep = Set(items.compactMap { item in item.media.map { recordName(item.id, $0) } })
        var discarded = Set<URL>(), retained = Set<URL>(), records = [URL](), failures = [String]()
        if let replaced, let folder = store.container(of: replaced) { discarded.insert(folder) }
        do {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for file in files {
                guard let id = scopedMediaID(of: file) else { continue }
                let remove = ids.contains(id) && !keep.contains(file.lastPathComponent)
                if remove { records.append(file) }
                do {
                    let record = try JSONDecoder().decode(MediaBookmarkRecord.self, from: Data(contentsOf: file))
                    var stale = false
                    let url = try URL(resolvingBookmarkData: record.bookmark, options: bookmarkOptions,
                                      relativeTo: nil, bookmarkDataIsStale: &stale)
                    guard let folder = store.container(of: url) else { continue }
                    if remove { discarded.insert(folder) } else { retained.insert(folder) }
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                    continue
                } catch { failures.append("\(file.path)：\(error.localizedDescription)") }
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        catch { return [error.localizedDescription] }
        if failures.isEmpty { records.append(contentsOf: discarded.subtracting(retained)) }
        for target in records {
            do { try FileManager.default.removeItem(at: target) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
            catch { failures.append("\(target.path)：\(error.localizedDescription)") }
        }
        return failures
    }

    private func scopedRecordURL(mediaID: UUID, identity: MediaIdentity) throws -> URL {
        try baseDirectory().appending(path: Self.recordName(mediaID, identity))
    }

    // Only identity-scoped names can be opened by resolveLocal. Keep malformed
    // scoped records in the scan so decoding failures still protect managed files.
    private static func scopedMediaID(of file: URL) -> UUID? {
        let name = file.lastPathComponent
        guard file.pathExtension == "json", name.dropFirst(36).first == "-" else { return nil }
        return UUID(uuidString: String(name.prefix(36)))
    }

    private static func recordName(_ id: UUID, _ media: MediaIdentity) -> String {
        "\(id.uuidString)-\(media.fingerprint)-\(media.audioTrackID).json"
    }
}

private struct MediaBookmarkRecord: Codable {
    let formatVersion: Int
    let mediaID: UUID
    let identity: MediaIdentity
    let bookmark: Data

    private enum CodingKeys: String, CodingKey {
        case formatVersion
        case mediaID = "projectID"
        case identity
        case bookmark
    }
}
