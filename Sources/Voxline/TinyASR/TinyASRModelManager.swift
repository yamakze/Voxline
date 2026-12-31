import Foundation
import Observation

@MainActor @Observable
public final class TinyASRModelManager {
    public static let shared = TinyASRModelManager()
    public let store: TinyASRModelStore
    public private(set) var installed = Set<String>()
    public private(set) var bytes: Int64 = 0
    public private(set) var downloading: String?
    public private(set) var packFailure: (id: String, message: String)?
    public private(set) var storageError: String?
    public var hasActiveDownloads: Bool { downloading != nil }
    private var downloadTask: Task<Void, Never>?

    public init(store: TinyASRModelStore = .shared) {
        self.store = store
    }

    public func refresh() async {
        do {
            let inventory = try await store.inventory()
            installed = inventory.installed
            bytes = inventory.bytes
            storageError = nil
        } catch {
            storageError = error.localizedDescription
        }
    }

    public func install(_ pack: TinyASRPack) {
        guard downloading == nil else { return }
        downloading = pack.id
        packFailure = nil
        downloadTask = Task {
            defer { downloading = nil; downloadTask = nil }
            do { try await store.download(pack) }
            catch is CancellationError {}
            catch { if !Task.isCancelled { packFailure = (pack.id, error.localizedDescription) } }
            await refresh()
        }
    }

    public func cancel() {
        downloadTask?.cancel()
    }

    public func remove(_ pack: TinyASRPack) async {
        packFailure = nil
        do { try await store.remove(pack) }
        catch { packFailure = (pack.id, error.localizedDescription) }
        await refresh()
    }
}
