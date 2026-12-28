import Foundation
import Testing

@MainActor
final class Benchmark {
    let env = ProcessInfo.processInfo.environment
    let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var fixtures: URL { root.appending(path: "Tests/VoxlineMediaTests/Fixtures") }
    var media: URL { env["MEDIA"].map { URL(filePath: $0) } ?? fixtures.appending(path: "multi-audio.mov") }
    var values = [String: Double]()
    var notes = [String: String]()

    func usage() throws -> rusage_info_v4 {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        try #require(status == 0)
        return info
    }

    func distribution(_ key: String, milliseconds: [Double]) {
        let sorted = milliseconds.sorted()
        for p in [50, 95, 99] {
            values["\(key).p\(p).ms"] = sorted[max(0, (p * sorted.count - 1) / 100)]
        }
        values[key + ".over100ms"] = Double(sorted.count { $0 > 100 })
    }

    func measure<T>(_ name: String, _ operation: @MainActor () async throws -> T) async rethrows -> T {
        let start = ContinuousClock.now
        let result = try await operation()
        values[name + ".ms"] = start.duration(to: .now).milliseconds
        return result
    }

    func measureIO<T>(_ name: String, _ operation: @MainActor () async throws -> T) async throws -> T {
        let before = try usage()
        let start = ContinuousClock.now
        let result = try await operation()
        values[name + ".ms"] = start.duration(to: .now).milliseconds
        values[name + ".writtenMiB"] = Double(try usage().ri_diskio_byteswritten - before.ri_diskio_byteswritten) / 1048576
        return result
    }
}

extension Duration {
    var milliseconds: Double {
        let parts = components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["VOXLINE_BENCH_OUTPUT"] != nil))
@MainActor func benchmarkVoxline() async throws {
    let env = ProcessInfo.processInfo.environment
    let output = URL(filePath: try #require(env["VOXLINE_BENCH_OUTPUT"]))
    let suite = try #require(env["SUITE"])
    let count = try #require(env["RUNS"].flatMap(Int.init))
    struct Run: Encodable {
        let values: [String: Double]
        let notes: [String: String]
    }
    var runs = [Run]()
    for _ in 0..<count {
        let bench = Benchmark()
        try FileManager.default.createDirectory(at: bench.directory, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: bench.directory) }
            catch { Issue.record(error) }
        }
        let start = try bench.usage()
        switch suite {
        case "speech": try await bench.speech()
        case "workflow": try await bench.workflow()
        case "playback": try await bench.playback()
        case "video": try await bench.video()
        case "download": try await bench.download()
        default: throw CocoaError(.fileReadUnknown)
        }
        let end = try bench.usage()
        bench.values["process.peakMiB"] = Double(end.ri_lifetime_max_phys_footprint) / 1048576
        bench.values["process.endMiB"] = Double(end.ri_phys_footprint) / 1048576
        bench.values["process.writtenMiB"] = Double(end.ri_diskio_byteswritten - start.ri_diskio_byteswritten) / 1048576
        runs.append(Run(values: bench.values, notes: bench.notes))
    }
    try JSONEncoder().encode(runs).write(to: output)
}
