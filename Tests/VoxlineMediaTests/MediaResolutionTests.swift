import Foundation
import Testing
import VoxlineCore
@testable import VoxlineMedia

private actor MockResolverHTTPClient: ResolverHTTPClient {
    private let handler: @Sendable (ResolverHTTPRequest) async throws -> ResolverHTTPResponse
    private(set) var recordedRequests: [ResolverHTTPRequest] = []

    init(handler: @escaping @Sendable (ResolverHTTPRequest) async throws -> ResolverHTTPResponse) {
        self.handler = handler
    }

    func send(_ request: ResolverHTTPRequest) async throws -> ResolverHTTPResponse {
        recordedRequests.append(request)
        return try await handler(request)
    }
}

private actor InMemoryResolverVault: MediaResolverCredentialVault {
    private var storage: [String: String] = [:]

    func read(resolverID: String, key: String) -> String? {
        storage["\(resolverID)::\(key)"]
    }

    func write(_ value: String?, resolverID: String, key: String) {
        let composite = "\(resolverID)::\(key)"
        if let value, !value.isEmpty { storage[composite] = value }
        else { storage.removeValue(forKey: composite) }
    }
}

@Suite("Media URL Resolution")
struct MediaResolutionTests {
    @Test func manifestValidationAndHostSpecificity() throws {
        let exact = MediaResolverManifest(id: "site.exact", name: "Exact", version: "1.0", hosts: ["video.example.com"])
        let wildcardSub = MediaResolverManifest(id: "site.sub", name: "Sub", version: "1.0", hosts: ["*.example.com"])
        let pathOnly = MediaResolverManifest(id: "site.rss", name: "RSS", version: "1.0", hosts: ["*"], pathPatterns: ["\\.rss$"])
        let global = MediaResolverManifest(id: "site.all", name: "All", version: "1.0", hosts: ["*"])
        try exact.validate()
        try wildcardSub.validate()
        try pathOnly.validate()
        try global.validate()

        let url = URL(string: "https://video.example.com/feed.rss")!
        let exactScore = try #require(exact.matchSpecificity(for: url))
        let subScore = try #require(wildcardSub.matchSpecificity(for: url))
        let pathScore = try #require(pathOnly.matchSpecificity(for: url))
        let globalScore = try #require(global.matchSpecificity(for: url))
        #expect(exactScore > subScore)
        #expect(subScore > pathScore)
        #expect(pathScore > globalScore)
        #expect(pathOnly.matchSpecificity(for: URL(string: "https://other.example/video.mp4")!) == nil)

        let badID = MediaResolverManifest(id: "bad id!", name: "Bad", version: "1.0", hosts: ["*"])
        #expect(throws: MediaResolverError.self) { try badID.validate() }
    }

    @Test func jsRuntimeBridgesFetchCryptoSettingsAndSubtitles() async throws {
        let client = MockResolverHTTPClient { request in
            if request.url.path == "/meta" {
                let json = """
                {
                  "title": "Sample Episode",
                  "media": "https://cdn.example.com/ep1.m4a",
                  "sub": "https://cdn.example.com/ep1.srt"
                }
                """
                return ResolverHTTPResponse(status: 200, url: request.url, body: Data(json.utf8))
            }
            return ResolverHTTPResponse(status: 404, url: request.url)
        }
        let script = """
        defineResolver({
          id: "test.custom",
          name: "Custom Test",
          version: "1.2.0",
          hosts: ["example.com"],
          settings: [{ key: "token", label: "Token", secret: true }],
          async resolve(input, ctx) {
            var res = await ctx.fetch("https://api.example.com/meta", {
              headers: { "X-Token": ctx.settings.token, "X-Sig": ctx.crypto.sha256("voxline") }
            });
            var data = await res.json();
            return {
              title: data.title,
              items: [{
                title: data.title,
                streams: [{
                  label: ctx.crypto.md5("hi").slice(0, 6),
                  kind: "audio",
                  format: "m4a",
                  url: data.media,
                  headers: { "X-B64": ctx.crypto.base64Encode("ok") }
                }],
                subtitles: [{ label: "EN", language: "en", format: "srt", url: data.sub }]
              }]
            };
          }
        });
        """
        let runtime = JSResolverRuntime(httpClient: client)
        let collection = try await runtime.resolve(
            script: script,
            input: MediaResolverInput(url: URL(string: "https://example.com/watch/1")!),
            settings: ["token": "secret-123"]
        )
        #expect(collection.resolverID == "test.custom")
        #expect(collection.items.count == 1)
        let item = try #require(collection.items.first)
        #expect(item.title == "Sample Episode")
        #expect(item.streams.first?.format == .m4a)
        #expect(item.streams.first?.headers["X-B64"] == "b2s=")
        #expect(item.subtitles.first?.format == .srt)

        let requests = await client.recordedRequests
        #expect(requests.count == 1)
        #expect(requests[0].headers["X-Token"] == "secret-123")
        #expect(requests[0].headers["X-Sig"]?.count == 64)
    }

    @Test @MainActor func missingExecutionLimitDisablesOnlyScripts() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = MockResolverHTTPClient { request in
            ResolverHTTPResponse(status: 200, url: request.url, headers: ["content-type": "audio/mpeg"])
        }
        var runtime = JSResolverRuntime(httpClient: client)
        runtime.setExecutionLimit = nil
        let url = URL(string: "https://example.com/audio.mp3")!
        let unavailable = MediaResolverError.scriptRuntimeUnavailable
        await #expect(throws: unavailable) { try await runtime.inspectManifest(script: "throw Error()") }
        await #expect(throws: unavailable) { try await runtime.resolve(script: "throw Error()", input: .init(url: url)) }

        let store = MediaResolverStore(directory: directory, runtime: runtime)
        let result = try await store.resolve(url: url)
        #expect(result.resolverID == BuiltinMediaResolvers.directID)
        #expect(store.errorMessage == unavailable.localizedDescription)
        try store.setEnabled(false, id: result.resolverID)
        let reloaded = MediaResolverStore(directory: directory, runtime: runtime)
        await reloaded.load()
        #expect(reloaded.resolvers.map(\.isEnabled) == [false])
    }

    @Test func runawayResolveReleasesVMAndNextResolutionSucceeds() async throws {
        let script = """
        defineResolver({
          id: "test.loop", name: "Loop", version: "1", hosts: ["*"],
          resolve(input) {
            if (input.url.endsWith("/loop")) while (true) {}
            return { streams: [{ url: input.url }] };
          }
        });
        """
        // The JS fetch bridge retains its client until the VM exits, even if
        // the Swift timeout has already resumed the caller.
        weak var retainedClient: MockResolverHTTPClient?
        do {
            let client = MockResolverHTTPClient { _ in throw MediaResolverError.invalidURL }
            retainedClient = client
            let runtime = JSResolverRuntime(httpClient: client, timeoutSeconds: 0.25)
            await #expect(throws: MediaResolverError.scriptTimeout) {
                try await runtime.resolve(script: script, input: .init(url: URL(string: "https://example.com/loop")!))
            }
            let url = URL(string: "https://example.com/next.mp3")!
            let result = try await runtime.resolve(script: script, input: .init(url: url))
            #expect(result.items.first?.streams.first?.url == url)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while retainedClient != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(retainedClient == nil)
    }

    @Test func jsRuntimeRejectsFileSchemeAndEnforcesTimeout() async throws {
        let client = MockResolverHTTPClient { _ in
            try await Task.sleep(for: .seconds(5))
            return ResolverHTTPResponse(status: 200, url: URL(string: "https://example.com")!)
        }
        let runtime = JSResolverRuntime(httpClient: client, timeoutSeconds: 0.25)

        await #expect(throws: MediaResolverError.scriptTimeout) {
            _ = try await runtime.inspectManifest(script: "while (true) {}")
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await runtime.resolve(script: "while (true) {}", input: .init(url: URL(string: "https://example.com")!))
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let fileScript = """
        defineResolver({
          id: "test.file",
          name: "File",
          version: "1.0",
          hosts: ["*"],
          async resolve(input, ctx) {
            await ctx.fetch("file:///etc/passwd");
            return { items: [] };
          }
        });
        """
        await #expect(throws: MediaResolverError.self) {
            _ = try await runtime.resolve(script: fileScript, input: .init(url: URL(string: "https://example.com")!))
        }

        let slowScript = """
        defineResolver({
          id: "test.slow",
          name: "Slow",
          version: "1.0",
          hosts: ["*"],
          async resolve(input, ctx) {
            await ctx.fetch("https://slow.example.com");
            return { items: [] };
          }
        });
        """
        await #expect(throws: MediaResolverError.scriptTimeout) {
            _ = try await runtime.resolve(script: slowScript, input: .init(url: URL(string: "https://slow.example.com")!))
        }
    }

    @Test func directResolverProbesHeadersAndFallbackRange() async throws {
        let client = MockResolverHTTPClient { request in
            if request.method == "HEAD" {
                return ResolverHTTPResponse(status: 405, url: request.url)
            }
            return ResolverHTTPResponse(
                status: 206,
                url: URL(string: "https://cdn.example.com/download/42")!,
                headers: [
                    "content-type": "audio/mpeg",
                    "content-length": "1", "content-range": "bytes 0-0/987654",
                    "content-disposition": "attachment; filename=\"Weekly Talk.mp3\""
                ]
            )
        }
        let result = try await BuiltinMediaResolvers.resolveDirect(
            input: .init(url: URL(string: "https://example.com/r/42")!),
            httpClient: client
        )
        #expect(result.resolverID == BuiltinMediaResolvers.directID)
        let stream = try #require(result.items.first?.streams.first)
        #expect(result.items.first?.title == "Weekly Talk")
        #expect(stream.format == .mp3)
        #expect(stream.kind == .audio)
        #expect(stream.byteCount == 987654)
    }

    @Test func builtInPodcastAndBilibiliAndRemoteBridgeScriptsResolve() async throws {
        let client = MockResolverHTTPClient { request in
            let url = request.url.absoluteString
            if url.contains("podcast.example.com/feed.xml") {
                let xml = """
                <rss><channel><title>Tech Cast</title>
                <item><title>Ep 1 &amp; Intro</title>
                <enclosure url="https://cdn.example.com/ep1.mp3" type="audio/mpeg" length="12345" /></item>
                <item><enclosure url="https://cdn.example.com/v" type="video/mp4" /></item>
                <item><enclosure url="https://cdn.example.com/live" type="application/x-mpegURL" /></item>
                </channel></rss>
                """
                return ResolverHTTPResponse(status: 200, url: request.url, body: Data(xml.utf8))
            }
            if url.contains("b23.tv/short") {
                return ResolverHTTPResponse(status: 200, url: URL(string: "https://www.bilibili.com/video/BV1xx411c7mD")!)
            }
            if url.contains("x/web-interface/view") {
                let json = """
                {"code":0,"data":{"bvid":"BV1xx411c7mD","title":"Bili Demo","cid":101,"pages":[{"page":1,"cid":101,"part":"P1"}]}}
                """
                return ResolverHTTPResponse(status: 200, url: request.url, body: Data(json.utf8))
            }
            if url.contains("/player/wbi/v2") {
                let json = #"{"data":{"subtitle":{"subtitles":[{"lan":"zh","subtitle_url":"//cdn.example.com/captions"}]}}}"#
                return ResolverHTTPResponse(status: 200, url: request.url, body: Data(json.utf8))
            }
            if url.hasSuffix("/captions") {
                let json = #"{"body":[{"from":1.23,"to":2.5,"content":"hello"}]}"#
                return ResolverHTTPResponse(status: 200, url: request.url, body: Data(json.utf8))
            }
            if url.contains("fnval=16") {
                let json = """
                {"code":0,"data":{"dash":{"audio":[{"bandwidth":128000,"baseUrl":"https://upos.bilivideo.com/a.m4s"}]}}}
                """
                return ResolverHTTPResponse(status: 200, url: request.url, body: Data(json.utf8))
            }
            if url.contains("fnval=1") {
                if request.headers["Cookie"] == "segments" {
                    let json = #"{"code":0,"data":{"durl":[{"url":"https://cdn.example.com/1.mp4"},{"url":"https://cdn.example.com/2.mp4"}]}}"#
                    return ResolverHTTPResponse(status: 200, url: request.url, body: Data(json.utf8))
                }
                let json = """
                {"code":0,"data":{"durl":[{"url":"https://upos.bilivideo.com/v.mp4","size":2048000}]}}
                """
                return ResolverHTTPResponse(status: 200, url: request.url, body: Data(json.utf8))
            }
            if url == "http://127.0.0.1:9000" {
                let json = """
                {"status":"tunnel","url":"http://127.0.0.1:9000/tunnel/video.mp4","filename":"Clip.mp4"}
                """
                return ResolverHTTPResponse(status: 200, url: request.url, body: Data(json.utf8))
            }
            return ResolverHTTPResponse(status: 404, url: request.url)
        }

        let runtime = JSResolverRuntime(httpClient: client)

        let podcast = try await runtime.resolve(
            script: BuiltinMediaResolvers.Script.podcast.source(),
            input: .init(url: URL(string: "https://podcast.example.com/feed.xml")!)
        )
        #expect(podcast.title == "Tech Cast")
        #expect(podcast.items.first?.title == "Ep 1 & Intro")
        #expect(podcast.items.flatMap(\.streams).map(\.format) == [.mp3, .mp4, .hls])

        let bilibili = try await runtime.resolve(
            script: BuiltinMediaResolvers.Script.bilibili.source(),
            input: .init(url: URL(string: "https://b23.tv/short")!, preferAudioOnly: false),
            settings: ["cookie": "SESSDATA=abc"]
        )
        #expect(bilibili.items.first?.title == "Bili Demo")
        #expect(bilibili.items.first?.streams.map(\.format) == [.mp4, .m4a])

        let caption = try #require(bilibili.items.first?.subtitles.first)
        let selection = try await RemoteMediaMaterializer(httpClient: client).downloadSubtitle(caption)
        #expect(selection.entries.first?.startMilliseconds == 1230)
        #expect(selection.entries.first?.text == "hello")
        await #expect(throws: MediaResolverError.scriptFailed("Invalid part: 4")) {
            _ = try await runtime.resolve(script: BuiltinMediaResolvers.Script.bilibili.source(),
                input: .init(url: URL(string: "https://www.bilibili.com/video/BV1xx411c7mD?p=4")!))
        }

        await #expect(throws: MediaResolverError.scriptFailed("Segmented MP4 is unsupported: P1")) {
            _ = try await runtime.resolve(script: BuiltinMediaResolvers.Script.bilibili.source(),
                input: .init(url: URL(string: "https://www.bilibili.com/video/BV1xx411c7mD")!),
                settings: ["cookie": "segments"])
        }
        let bridge = try await runtime.resolve(
            script: BuiltinMediaResolvers.Script.remoteBridge.source(),
            input: .init(url: URL(string: "https://youtu.be/dQw4w9WgXcQ")!),
            settings: ["endpoint": "http://127.0.0.1:9000", "apiKey": "k123", "mode": "cobalt"]
        )
        #expect(bridge.items.first?.title == "Clip")
        #expect(bridge.items.first?.streams.first?.format == .mp4)
    }

    @Test @MainActor func storePersistsCustomOverridesSettingsAndRoutesInPriorityOrder() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("voxline-resolver-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let client = MockResolverHTTPClient { request in
            if request.url.absoluteString == "http://127.0.0.1:9000" {
                let json = #"{"status":"redirect","url":"https://cdn.example.com/out.m4a","filename":"Remote.m4a"}"#
                return ResolverHTTPResponse(status: 200, url: request.url, body: Data(json.utf8))
            }
            return ResolverHTTPResponse(status: 404, url: request.url)
        }
        let vault = InMemoryResolverVault()
        let store = MediaResolverStore(directory: tempDir, runtime: JSResolverRuntime(httpClient: client), credentialVault: vault)

        await store.load()
        let id = "dev.voxline.bilibili"
        try await store.saveSettings(["cookie": "original"], for: id)
        // Override built-in Bilibili resolver
        let overrideScript = """
        defineResolver({
          id: "dev.voxline.bilibili",
          name: "Bilibili Custom",
          settings: [{key:"cookie", label:"Cookie", secret:true}],
          version: "2.0.0",
          hosts: ["bilibili.com", "*.bilibili.com"],
          async resolve(input, ctx) {
            return { title: "Override", items: [{ title: "Override", streams: [{ label: "M4A", kind: "audio", format: "m4a", url: "https://cdn.example.com/b.m4a" }] }] };
          }
        });
        """
        let file = tempDir.appending(path: "override.js")
        try overrideScript.write(to: file, atomically: true, encoding: .utf8)
        let pending = try await store.inspectImport(from: file)
        #expect(pending.replacing?.origin == .bundled)
        try await store.install(pending)
        #expect(try await store.settingsValues(for: id)["cookie"] == nil)
        try await store.saveSettings(["cookie": "custom"], for: id)

        let overridden = try await store.resolve(url: URL(string: "https://www.bilibili.com/video/BV1xx411c7mD")!)
        #expect(overridden.resolverName == "Bilibili Custom")
        #expect(overridden.items.first?.title == "Override")

        // Configure remote bridge secret & plain settings and verify reload persistence
        try await store.saveSettings(["endpoint": "http://127.0.0.1:9000", "apiKey": "secret-key"], for: "dev.voxline.remote-bridge")
        let reloaded = MediaResolverStore(directory: tempDir, runtime: JSResolverRuntime(httpClient: client), credentialVault: vault)
        await reloaded.load()
        let saved = try await reloaded.settingsValues(for: "dev.voxline.remote-bridge")
        #expect(saved["endpoint"] == "http://127.0.0.1:9000")
        #expect(saved["apiKey"] == "secret-key")

        // Wildcard fallback resolves unknown host through configured Remote Bridge
        let remote = try await reloaded.resolve(url: URL(string: "https://youtu.be/abc")!)
        #expect(remote.resolverID == "dev.voxline.remote-bridge")
        #expect(remote.items.first?.streams.first?.format == .m4a)

        // Removing override restores built-in Bilibili
        try await reloaded.removeCustom(id: "dev.voxline.bilibili")
        let restored = try #require(reloaded.resolvers.first { $0.id == "dev.voxline.bilibili" })
        #expect(restored.origin == .bundled)
        #expect(try await reloaded.settingsValues(for: id)["cookie"] == "original")
    }

    @Test func materializerSanitizesNamesAndParsesSubtitles() async throws {
        #expect(RemoteMediaMaterializer.sanitizedFilename("  a/b:c*?\"<>|  ") == "a b c")
        #expect(RemoteMediaMaterializer.sanitizedFilename("...") == "media")

        let srt = "1\n00:00:00,000 --> 00:00:01,500\nHello Voxline\n"
        let client = MockResolverHTTPClient { request in
            ResolverHTTPResponse(status: 200, url: request.url, body: Data(srt.utf8))
        }
        let materializer = RemoteMediaMaterializer(httpClient: client)
        let selection = try await materializer.downloadSubtitle(
            ResolvedMediaSubtitle(label: "English", language: "en", format: .srt,
                                  url: URL(string: "https://cdn.example.com/en.srt")!)
        )
        #expect(selection.entries.count == 1)
        #expect(selection.entries[0].text == "Hello Voxline")
    }
}

extension MediaResolutionTests {
    @Test(.timeLimit(.minutes(1))) func loopbackDownloadAndSubtitleRollback() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appending(path: "subtitle-requested")
        let server = Process(), pipe = Pipe()
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Distribution/media_server.py")
        server.executableURL = URL(filePath: "/usr/bin/env")
        server.arguments = ["python3", script.path, marker.path]
        server.standardOutput = pipe
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = try #require(URL(string: "http://127.0.0.1:\(port)"))
        let result = try await BuiltinMediaResolvers.resolveDirect(input: .init(url: base.appending(path: "entry")),
                                                                   httpClient: URLSessionResolverHTTPClient())
        let stream = try #require(result.items.first?.streams.first)
        #expect(stream.byteCount == 5 && stream.url.path == "/media")
        let storage = ManagedMediaStore(applicationSupport: root)
        let loader = RemoteMediaMaterializer(storage: storage)
        let media: RemoteMediaMaterializer.Selection = ("episode", stream, nil)
        let saved = try await loader.materialize([media]) { _, _ in }
        let url = try #require(saved.first?.url)
        #expect(try Data(contentsOf: url) == Data("audio".utf8))
        let containers = url.deletingLastPathComponent().deletingLastPathComponent()
        storage.discard([url])
        let missing = ResolvedMediaSubtitle(label: "missing", format: .srt, url: base.appending(path: "missing"))
        await #expect(throws: MediaResolverError.downloadFailed("HTTP 404")) {
            _ = try await loader.materialize([media, ("second", stream, missing)]) { _, _ in }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: containers.path).isEmpty)
        let pending = ResolvedMediaSubtitle(label: "pending", format: .srt, url: base.appending(path: "pending"))
        let task = Task { try await loader.materialize([("third", stream, pending)]) { _, _ in } }
        defer { task.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: marker.path) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: containers.path).isEmpty)
    }
}
