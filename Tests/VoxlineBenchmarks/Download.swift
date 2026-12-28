import Foundation
import Testing
import VoxlineCore
@testable import VoxlineMedia

// Fixed API latency and payloads exercise the shipped scripts without using credentials or a public CDN.
private actor FixtureClient: ResolverHTTPClient {
    let delay: Int
    private(set) var requests = 0
    init(delay: Int) { self.delay = delay }

    func send(_ request: ResolverHTTPRequest) async throws -> ResolverHTTPResponse {
        requests += 1
        try await Task.sleep(for: .milliseconds(delay))
        let body: String
        switch request.url.path {
        case "/x/web-interface/view":
            let pages = (1...20).map { #"{"page":\#($0),"cid":\#($0)}"# }.joined(separator: ",")
            body = #"{"code":0,"data":{"bvid":"BV1xx411c7mD","title":"Demo","pages":[\#(pages)]}}"#
        case "/x/player/playurl":
            body = request.url.query?.contains("fnval=16") == true
                ? #"{"code":0,"data":{"dash":{"audio":[{"baseUrl":"https://cdn.example/a.m4a"}]}}}"#
                : #"{"code":0,"data":{"durl":[{"url":"https://cdn.example/v.mp4"}]}}"#
        case "/feed.xml":
            let items = (1...50).map { #"<item><title>Ep \#($0)</title><enclosure url="https://cdn.example/\#($0).mp3" type="audio/mpeg"/></item>"# }
            body = "<rss><channel><title>Demo</title>" + items.joined() + "</channel></rss>"
        case "/bridge":
            body = #"{"status":"tunnel","url":"https://cdn.example/a.mp4","filename":"Clip.mp4"}"#
        default: throw URLError(.badURL)
        }
        return .init(status: 200, url: request.url, body: Data(body.utf8))
    }
}

extension Benchmark {
    func download() async throws {
        let delay = try #require(env["LATENCY_MS"].flatMap(Int.init))
        let bili = "https://www.bilibili.com/video/BV1xx411c7mD"
        for (script, url, count) in [(BuiltinMediaResolvers.Script.bilibili, bili + "?p=1", 1),
                                     (.bilibili, bili, 20), (.podcast, "https://example.org/feed.xml", 50),
                                     (.remoteBridge, "https://example.org/clip", 1)] {
            let client = FixtureClient(delay: delay)
            let label = "resolve.\(script.rawValue).\(count)"
            let collection = try await measure(label) {
                try await JSResolverRuntime(httpClient: client).resolve(script: script.source(),
                    input: .init(url: URL(string: url)!), settings: ["endpoint": "https://example.org/bridge"])
            }
            try #require(collection.items.count == count)
            values[label + ".requests"] = Double(await client.requests)
        }

        let server = Process(), pipe = Pipe()
        server.executableURL = URL(filePath: "/usr/bin/env")
        server.arguments = ["python3", fixtures.appending(path: "media_server.py").path, directory.appending(path: "marker").path]
        server.environment = env.merging(["VOXLINE_FIXTURE_LATENCY": String(delay), "VOXLINE_FIXTURE_RATE": env["RATE_MIB"]!]) { _, new in new }
        server.standardOutput = pipe
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let base = try #require(URL(string: "http://127.0.0.1:\(port)"))
        let client = URLSessionResolverHTTPClient()
        let storage = ManagedMediaStore(applicationSupport: directory)
        let loader = RemoteMediaMaterializer(storage: storage)
        let direct = try await measure("resolve.direct") {
            try await BuiltinMediaResolvers.resolveDirect(input: .init(url: base.appending(path: "large")), httpClient: client)
        }
        let large = try #require(direct.items.first?.streams.first)
        let dash = ResolvedMediaStream(label: "DASH", kind: .video, format: .mp4, url: base.appending(path: "video"),
                                       audioURL: base.appending(path: "audio"))
        var previous = 0
        for (name, stream) in [("range", large), ("dash", dash)] {
            let result = try await measure(name) { try await loader.materialize([(name, stream, nil)]) { _, _ in } }
            let file = try #require(result.first)
            let bytes = try #require(file.url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            let response = try await client.send(.init(url: base.appending(path: "bytes")))
            let total = try #require(Int(response.text))
            let received = total - previous
            previous = total
            try #require(bytes > 0 && received > 0)
            if name == "range" { try #require(Int64(bytes) == large.byteCount && received == bytes) }
            values[name + ".bodyMiB"] = Double(received) / 1048576
            values[name + ".outputMiB"] = Double(bytes) / 1048576
            values[name + ".MiBps"] = Double(received) / 1048576 * 1000 / values[name + ".ms"]!
            file.lease?.release()
            storage.discard([file.url])
        }
        if let address = env["LIVE_URL"] {
            let url = try #require(URL(string: address))
            let collection = try await measure("live.resolve") {
                if let endpoint = env["LIVE_ENDPOINT"] {
                    return try await JSResolverRuntime().resolve(script: BuiltinMediaResolvers.Script.remoteBridge.source(),
                        input: .init(url: url), settings: ["endpoint": endpoint])
                }
                if ["rss", "xml"].contains(url.pathExtension.lowercased()) {
                    return try await JSResolverRuntime().resolve(script: BuiltinMediaResolvers.Script.podcast.source(), input: .init(url: url))
                }
                if url.host() == "www.bilibili.com" || url.host() == "b23.tv" {
                    return try await JSResolverRuntime().resolve(script: BuiltinMediaResolvers.Script.bilibili.source(), input: .init(url: url))
                }
                return try await BuiltinMediaResolvers.resolveDirect(input: .init(url: url), httpClient: client)
            }
            values["live.items"] = Double(collection.items.count)
            if env["LIVE_DOWNLOAD"] == "1" {
                let item = try #require(collection.items.first)
                let stream = try #require(item.preferredStream(audioOnly: false) ?? item.streams.first)
                let result = try await measure("live.download") {
                    try await loader.materialize([("live", stream, nil)]) { _, _ in }
                }
                let file = try #require(result.first)
                let bytes = try #require(file.url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                values["live.outputMiB"] = Double(bytes) / 1048576
                file.lease?.release()
                storage.discard([file.url])
            }
        }
    }
}
