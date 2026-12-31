import CryptoKit
import Darwin
import Foundation
import VoxlineCore
import zlib

public enum TinyASRError: LocalizedError, Equatable, TranscriptionBlockingError {
    case missingPack, invalidPack, busy

    public var blocksTranscription: Bool {
        self == .missingPack || self == .invalidPack
    }

    public var errorDescription: String? {
        switch self {
        case .missingPack: String(localized: "请先下载所选的 TinyASR 语言包。", bundle: voxlineLocalizationBundle)
        case .invalidPack: String(localized: "TinyASR 语言包校验失败，请重新下载。", bundle: voxlineLocalizationBundle)
        case .busy: String(localized: "TinyASR 正在下载或转写，请稍后再试。", bundle: voxlineLocalizationBundle)
        }
    }
}

public actor TinyASRModelStore {
    public struct Inventory: Sendable, Equatable {
        public let installed: Set<String>
        public let bytes: Int64
    }

    public static let shared = TinyASRModelStore(directory: URL.applicationSupportDirectory
        .appending(path: "Voxline/Models/TinyASR"))
    public nonisolated let directory: URL
    private var isDownloading = false
    private var activeRecognitions = 0

    public init(directory: URL) { self.directory = directory }

    nonisolated func url(_ pack: TinyASRPack) -> URL { directory.appending(path: pack.id) }

    private func hasFile(_ pack: TinyASRPack) -> Bool {
        (try? url(pack).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    public func installed(_ pack: TinyASRPack) -> Bool {
        hasFile(pack) && hasFile(.vad)
    }

    public func inventory() throws -> Inventory {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return Inventory(installed: [], bytes: 0) }
        let entries = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        var files = Set<String>()
        var bytes: Int64 = 0
        for entry in entries {
            let name = entry.lastPathComponent
            if !isDownloading, name.hasPrefix("tinyasr-"), name.hasSuffix(".tmp") {
                try? fm.removeItem(at: entry)
                continue
            }
            guard TinyASRPack.knownAssetIDs.contains(name) else { continue }
            let values = try entry.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            files.insert(name)
            bytes += Int64(values.fileSize ?? 0)
        }
        let installed = files.contains(TinyASRPack.vad.id)
            ? Set(TinyASRPack.all.map(\.id).filter(files.contains))
            : Set<String>()
        return Inventory(installed: installed, bytes: bytes)
    }

    public func remove(_ pack: TinyASRPack) throws {
        guard !isDownloading, activeRecognitions == 0 else { throw TinyASRError.busy }
        try FileManager.default.removeItem(at: url(pack))
        try removeOrphanedVAD()
    }

    public func download(_ pack: TinyASRPack) async throws {
        guard !isDownloading else { throw TinyASRError.busy }
        isDownloading = true
        defer { isDownloading = false }
        do {
            for asset in [TinyASRPack.vad, pack] where !hasFile(asset) {
                try Task.checkCancellation()
                let base = URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/")!
                let remote = base.appending(path: "\(TinyASRPack.revision)/models/\(asset.id).gz")
                let (archive, response) = try await URLSession.shared.download(from: remote)
                defer { try? FileManager.default.removeItem(at: archive) }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                try await install(asset, archive: archive)
            }
        } catch {
            try? removeOrphanedVAD()
            throw error
        }
    }

    func withInstalledPack<T: Sendable>(_ pack: TinyASRPack,
                                        operation: @Sendable (URL, URL) async throws -> T) async throws -> T {
        guard installed(pack) else { throw TinyASRError.missingPack }
        activeRecognitions += 1
        defer { activeRecognitions -= 1 }
        return try await operation(url(pack), url(.vad))
    }

    private func removeOrphanedVAD() throws {
        guard !TinyASRPack.all.contains(where: hasFile), hasFile(.vad) else { return }
        try FileManager.default.removeItem(at: url(.vad))
    }

    @concurrent func install(_ asset: TinyASRPack, archive: URL) async throws {
        try Self.verifyArchive(asset, archive: archive)
        guard let input = gzopen(archive.path, "rb") else { throw TinyASRError.invalidPack }
        defer { gzclose(input) }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appending(path: "tinyasr-\(UUID().uuidString).tmp")
        try Data().write(to: temporary)
        defer { try? fm.removeItem(at: temporary) }
        let output = try FileHandle(forWritingTo: temporary)
        defer { try? output.close() }
        var buffer = Data(count: 128 * 1024)
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { gzread(input, $0.baseAddress, UInt32($0.count)) }
            guard count >= 0 else { throw TinyASRError.invalidPack }
            if count == 0 { break }
            try output.write(contentsOf: buffer.prefix(Int(count)))
        }
        try output.close()
        try Task.checkCancellation()
        let destination = url(asset)
        guard rename(temporary.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func verifyArchive(_ asset: TinyASRPack, archive: URL) throws {
        let reader = try FileHandle(forReadingFrom: archive)
        defer { try? reader.close() }
        var hasher = SHA256()
        var total = 0
        while let chunk = try reader.read(upToCount: 128 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            total += chunk.count
            guard total <= asset.bytes else { throw TinyASRError.invalidPack }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard total == asset.bytes, digest == asset.digest else { throw TinyASRError.invalidPack }
    }
}
