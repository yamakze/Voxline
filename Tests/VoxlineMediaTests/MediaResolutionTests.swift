import Foundation
import AVFoundation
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
        #expect(subScore >= 200)
        #expect(pathScore < 200 && pathScore > globalScore)
        #expect(pathOnly.matchSpecificity(for: URL(string: "https://other.example/video.mp4")!) == nil)

        let badID = MediaResolverManifest(id: "bad id!", name: "Bad", version: "1.0", hosts: ["*"])
        #expect(throws: MediaResolverError.self) { try badID.validate() }
    }

    @Test func jsRuntimeBridgesFetchCryptoSettingsAndEnforcesSecurity() async throws {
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
            if request.url.host == "slow.example.com" {
                try await Task.sleep(for: .seconds(5))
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
        let runtime = JSResolverRuntime(httpClient: client, timeoutSeconds: 0.25)
        let collection = try await runtime.resolve(
            script: script,
            input: MediaResolverInput(url: URL(string: "https://example.com/watch/1")!),
            settings: ["token": "secret-123"]
        )
        #expect(collection.resolverID == "test.custom")
        let item = try #require(collection.items.first)
        #expect(item.title == "Sample Episode")
        #expect(item.streams.first?.format == .m4a)
        #expect(item.streams.first?.headers["X-B64"] == "b2s=")
        #expect(item.subtitles.first?.format == .srt)
        let requests = await client.recordedRequests
        #expect(requests.count == 1)
        #expect(requests[0].headers["X-Token"] == "secret-123")
        #expect(requests[0].headers["X-Sig"]?.count == 64)

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await runtime.resolve(script: script, input: .init(url: URL(string: "https://example.com/1")!))
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }

        let fileScript = """
        defineResolver({
          id: "test.file", name: "File", version: "1.0", hosts: ["*"],
          async resolve(input, ctx) { await ctx.fetch("file:///etc/passwd"); return { items: [] }; }
        });
        """
        await #expect(throws: MediaResolverError.self) {
            _ = try await runtime.resolve(script: fileScript, input: .init(url: URL(string: "https://example.com")!))
        }

        let slowScript = """
        defineResolver({
          id: "test.slow", name: "Slow", version: "1.0", hosts: ["*"],
          async resolve(input, ctx) { await ctx.fetch("https://slow.example.com"); return { items: [] }; }
        });
        """
        await #expect(throws: MediaResolverError.scriptTimeout) {
            _ = try await runtime.resolve(script: slowScript, input: .init(url: URL(string: "https://slow.example.com")!))
        }
    }

    @Test func multipartBilibiliKeepsCallbacksAliveAndReturnsPartsInOrder() async throws {
        let pages = (1...92).map { #"{"page":\#($0),"cid":\#($0)}"# }.joined(separator: ",")
        let padding = String(repeating: "x", count: 36_000)
        let client = MockResolverHTTPClient { request in
            let json: String
            if request.url.path == "/x/web-interface/view" {
                json = #"{"code":0,"data":{"bvid":"BV1xx411c7mD","title":"Demo","pages":[\#(pages)]}}"#
            } else {
                let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems
                let cid = try #require(query?.first { $0.name == "cid" }?.value)
                if cid == "1" { try await Task.sleep(for: .milliseconds(50)) }
                if query?.contains(URLQueryItem(name: "fnval", value: "16")) == true {
                    json = #"{"code":0,"data":{"dash":{"audio":[{"baseUrl":"https://cdn.example.com/\#(cid).m4a"}],"extra":"\#(padding)"}}}"#
                } else {
                    json = #"{"code":0,"data":{"durl":[{"url":"https://cdn.example.com/\#(cid).mp4"}]}}"#
                }
            }
            return ResolverHTTPResponse(status: 200, url: request.url, body: Data(json.utf8))
        }
        let result = try await JSResolverRuntime(httpClient: client, timeoutSeconds: 5).resolve(
            script: BuiltinMediaResolvers.Script.bilibili.source(),
            input: .init(url: URL(string: "https://www.bilibili.com/video/BV1xx411c7mD")!))
        #expect(result.items.map(\.title) == (1...20).map { "Demo - P\($0)" })
        for (index, item) in result.items.enumerated() {
            #expect(item.streams.map { $0.url.lastPathComponent } == ["\(index + 1).mp4", "\(index + 1).m4a"])
        }
        #expect(await client.recordedRequests.count == 41)
    }

    @Test func podcastPrefixStopsAtFiftyCompleteEpisodesOrReloadsTheFeed() async throws {
        let script = try BuiltinMediaResolvers.Script.podcast.source()
        let url = URL(string: "https://podcast.example.com/feed.xml")!
        let episodes = (1...51).map {
            #"<item><title>Episode \#($0)</title><enclosure url="https://cdn.example.com/\#($0).mp3"/></item>"#
        }
        let xml = "<channel><title>Series</title>" + episodes.joined() + "</channel>"
        for count in [49, 50] {
            let prefix = "<channel><title>Series</title>" + episodes.prefix(count).joined() + "<item><title>Incomplete"
            let client = MockResolverHTTPClient { request in
                if request.headers["Range"] != nil {
                    return ResolverHTTPResponse(status: 206, url: url,
                                                headers: ["content-range": "bytes 0-\(prefix.utf8.count - 1)/\(xml.utf8.count)"],
                                                body: Data(prefix.utf8))
                }
                return ResolverHTTPResponse(status: 200, url: url, body: Data(xml.utf8))
            }
            let result = try await JSResolverRuntime(httpClient: client).resolve(script: script, input: .init(url: url))
            #expect(result.items.count == 50)
            #expect(result.items.last?.title == "Episode 50")
            #expect(await client.recordedRequests.count == (count == 50 ? 1 : 2))
        }
    }

    @Test func remoteBridgePreservesExactSizesWithoutProbingPickerFiles() async throws {
        let client = MockResolverHTTPClient { request in
            let json = request.url.path == "/custom"
                ? #"{"url":"https://cdn.example.com/video.mp4","filesize":23971246}"#
                : #"{"status":"picker","picker":[{"url":"https://cdn.example.com/a.mp4","byteCount":17000000},{"url":"https://cdn.example.com/b.mp4","filesize_approx":18000000}]}"#
            return ResolverHTTPResponse(status: 200, url: request.url, body: Data(json.utf8))
        }
        let runtime = JSResolverRuntime(httpClient: client)
        let script = try BuiltinMediaResolvers.Script.remoteBridge.source()
        let input = MediaResolverInput(url: URL(string: "https://example.com/watch")!)
        let custom = try await runtime.resolve(script: script, input: input,
                                               settings: ["endpoint": "https://bridge.example/custom", "mode": "custom"])
        #expect(custom.items.first?.streams.first?.byteCount == 23_971_246)
        let picker = try await runtime.resolve(script: script, input: input,
                                               settings: ["endpoint": "https://bridge.example/cobalt"])
        #expect(picker.items.map { $0.streams.first?.byteCount } == [17_000_000, nil])
        #expect(await client.recordedRequests.count == 2)
    }

    @Test func builtInPodcastBilibiliAndRemoteBridgeResolveAndTransformSubtitles() async throws {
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
                if request.headers["Cookie"] == "variants" {
                    let json = #"{"code":0,"data":{"dash":{"video":[{"height":720,"codecs":"avc1","baseUrl":"https://cdn.test/720"},{"height":1080,"codecs":"hev1","base_url":"https://cdn.test/1080"}],"audio":[{"baseUrl":"https://cdn.test/audio"}]}}}"#
                    return ResolverHTTPResponse(status: 200, url: request.url, body: Data(json.utf8))
                }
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

        let bilibiliScript = try BuiltinMediaResolvers.Script.bilibili.source()
        let bilibili = try await runtime.resolve(
            script: bilibiliScript,
            input: .init(url: URL(string: "https://b23.tv/short")!, preferAudioOnly: false),
            settings: ["cookie": "SESSDATA=abc"]
        )
        #expect(bilibili.items.first?.title == "Bili Demo")
        #expect(bilibili.items.first?.streams.map(\.format) == [.mp4, .m4a])

        let variants = try await runtime.resolve(script: bilibiliScript,
            input: .init(url: URL(string: "https://www.bilibili.com/video/BV1xx411c7mD")!), settings: ["cookie": "variants"])
        let streams = try #require(variants.items.first?.streams)
        #expect(streams.prefix(2).map(\.label) == ["1080p · HEVC", "720p · H.264"])
        #expect(streams.first?.audioURL?.path == "/audio")
        #expect(variants.items.first?.preferredStream(audioOnly: false)?.id == streams.first?.id)
        #expect(variants.items.first?.preferredStream(audioOnly: true)?.kind == .audio)
        #expect(streams.first?.headers["Cookie"] == nil)
        let caption = try #require(bilibili.items.first?.subtitles.first)
        #expect(caption.format == .srt && caption.usesResolverTransform)
        let selection = try await RemoteMediaMaterializer(httpClient: client).downloadSubtitle(caption) { sub in
            try await runtime.resolveSubtitle(script: bilibiliScript, subtitle: sub, settings: ["cookie": "SESSDATA=abc"])
        }
        #expect(selection.entries.first?.startMilliseconds == 1230)
        #expect(selection.entries.first?.text == "hello")

        await #expect(throws: MediaResolverError.self) {
            _ = try await runtime.resolve(script: bilibiliScript,
                input: .init(url: URL(string: "https://www.bilibili.com/video/BV1xx411c7mD?p=4")!))
        }

        // Segmented MP4 must be skipped while preserving the valid DASH M4A audio stream.
        let segmented = try await runtime.resolve(
            script: bilibiliScript,
            input: .init(url: URL(string: "https://www.bilibili.com/video/BV1xx411c7mD")!),
            settings: ["cookie": "segments"]
        )
        #expect(segmented.items.first?.streams.map(\.format) == [.m4a])

        let bridge = try await runtime.resolve(
            script: BuiltinMediaResolvers.Script.remoteBridge.source(),
            input: .init(url: URL(string: "https://youtu.be/dQw4w9WgXcQ")!),
            settings: ["endpoint": "http://127.0.0.1:9000", "apiKey": "k123", "mode": "cobalt"]
        )
        #expect(bridge.items.first?.title == "Clip")
        #expect(bridge.items.first?.streams.first?.format == .mp4)
    }

    @Test @MainActor func storeRoutesDirectLinksBeforeWildcardGuessesRecoversFailedLoadAndIsolatesOverrides() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("voxline-resolver-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let client = MockResolverHTTPClient { request in
            let url = request.url.absoluteString
            if url == "http://127.0.0.1:9000" {
                let json = #"{"status":"redirect","url":"https://cdn.example.com/out.m4a","filename":"Remote.m4a"}"#
                return ResolverHTTPResponse(status: 200, url: request.url, body: Data(json.utf8))
            }
            if url.contains("/episode/01.mp3") || url.contains("/episode/42") {
                return ResolverHTTPResponse(
                    status: 200, url: request.url,
                    headers: ["content-type": "audio/mpeg", "content-length": "512000"]
                )
            }
            return ResolverHTTPResponse(status: 404, url: request.url)
        }
        let vault = InMemoryResolverVault()

        // Corrupt config fails load, blocks writes so existing file is not overwritten, and recovers once fixed.
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let configFile = tempDir.appending(path: "config.json")
        try Data("not-json".utf8).write(to: configFile)
        let brokenStore = MediaResolverStore(directory: tempDir, runtime: JSResolverRuntime(httpClient: client), credentialVault: vault)
        await brokenStore.load()
        #expect(brokenStore.errorMessage != nil)
        #expect(throws: MediaResolverError.self) { try brokenStore.setEnabled(false, id: BuiltinMediaResolvers.directID) }
        #expect(try Data(contentsOf: configFile) == Data("not-json".utf8))
        try FileManager.default.removeItem(at: configFile)
        await brokenStore.load()
        #expect(brokenStore.errorMessage == nil && !brokenStore.resolvers.isEmpty)

        // Direct MP3 URL with `/episode/` path and extensionless `/episode/42` serving audio both resolve via Direct URL.
        let directWithPath = try await brokenStore.resolve(url: URL(string: "https://cdn.example.com/episode/01.mp3")!)
        #expect(directWithPath.resolverID == BuiltinMediaResolvers.directID)
        let directExtensionless = try await brokenStore.resolve(url: URL(string: "https://cdn.example.com/episode/42")!)
        #expect(directExtensionless.resolverID == BuiltinMediaResolvers.directID)

        // Remote import rejects file:// URLs.
        await #expect(throws: MediaResolverError.invalidURL) {
            _ = try await brokenStore.inspectRemoteImport(from: URL(fileURLWithPath: "/etc/hosts"))
        }

        // Override built-in Bilibili resolver with credential isolation, persist settings, and restore built-in.
        let id = "dev.voxline.bilibili"
        let beforeSave = try #require(brokenStore.resolvers.first { $0.id == id })
        let direct = try #require(brokenStore.resolvers.first { $0.id == BuiltinMediaResolvers.directID })
        try await brokenStore.saveSettings(["cookie": "original"], for: id)
        #expect(!brokenStore.resolvers.contains(beforeSave))
        #expect(brokenStore.resolvers.contains(direct))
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
        let pending = try await brokenStore.inspectFileImport(at: file)
        #expect(pending.replacing?.origin == .bundled)
        try await brokenStore.install(pending)
        #expect(try await brokenStore.settingsValues(for: id)["cookie"] == nil)
        try await brokenStore.saveSettings(["cookie": "custom"], for: id)

        let overridden = try await brokenStore.resolve(url: URL(string: "https://www.bilibili.com/video/BV1xx411c7mD")!)
        #expect(overridden.resolverName == "Bilibili Custom")

        try await brokenStore.saveSettings(["endpoint": "http://127.0.0.1:9000", "apiKey": "secret-key"], for: "dev.voxline.remote-bridge")
        let reloaded = MediaResolverStore(directory: tempDir, runtime: JSResolverRuntime(httpClient: client), credentialVault: vault)
        await reloaded.load()
        let saved = try await reloaded.settingsValues(for: "dev.voxline.remote-bridge")
        #expect(saved["endpoint"] == "http://127.0.0.1:9000" && saved["apiKey"] == "secret-key")

        let remote = try await reloaded.resolve(url: URL(string: "https://youtu.be/abc")!)
        #expect(remote.resolverID == "dev.voxline.remote-bridge")
        #expect(remote.items.first?.streams.first?.format == .m4a)

        try await reloaded.removeCustom(id: id)
        let restored = try #require(reloaded.resolvers.first { $0.id == id })
        #expect(restored.origin == .bundled)
        #expect(try await reloaded.settingsValues(for: id)["cookie"] == "original")
    }

    @Test(.timeLimit(.minutes(1))) func loopbackDirectProbeDownloadSubtitleAndRollback() async throws {
        #expect(RemoteMediaMaterializer.sanitizedFilename("  a/b:c*?\"<>|  ") == "a b c")
        #expect(RemoteMediaMaterializer.sanitizedFilename("...") == "media")

        let srt = "1\n00:00:00,000 --> 00:00:01,500\nHello Voxline\n"
        let srtClient = MockResolverHTTPClient { request in
            ResolverHTTPResponse(status: 200, url: request.url, body: Data(srt.utf8))
        }
        let srtSelection = try await RemoteMediaMaterializer(httpClient: srtClient).downloadSubtitle(
            ResolvedMediaSubtitle(label: "English", language: "en", format: .srt,
                                  url: URL(string: "https://cdn.example.com/en.srt")!)
        )
        #expect(srtSelection.entries.count == 1 && srtSelection.entries[0].text == "Hello Voxline")

        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appending(path: "subtitle-requested")
        let server = Process(), pipe = Pipe()
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "Fixtures/media_server.py")
        server.executableURL = URL(filePath: "/usr/bin/env")
        server.arguments = ["python3", script.path, marker.path]
        server.standardOutput = pipe
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = try #require(URL(string: "http://127.0.0.1:\(port)"))

        let client = URLSessionResolverHTTPClient()
        let ignoredRange = try await BuiltinMediaResolvers.resolveDirect(
            input: .init(url: base.appending(path: "ignores-range")), httpClient: client)
        #expect(ignoredRange.items.first?.streams.first?.byteCount == 16_777_233)
        let entry = base.appending(path: "entry")
        let redirect = try await client.send(.init(url: entry, followRedirects: false))
        #expect(redirect.status == 302)
        for path in ["oversize", "unbounded"] {
            await #expect(throws: MediaResolverError.responseTooLarge) {
                _ = try await client.send(.init(url: base.appending(path: path)))
            }
        }
        let result = try await BuiltinMediaResolvers.resolveDirect(input: .init(url: entry), httpClient: client)
        let stream = try #require(result.items.first?.streams.first)
        #expect(result.items.first?.title == "Weekly Talk")
        #expect(stream.format == .mp3 && stream.kind == .audio && stream.byteCount == 5 && stream.url.path == "/media")

        let storage = ManagedMediaStore(applicationSupport: root)
        let loader = RemoteMediaMaterializer(storage: storage)
        let media: RemoteMediaMaterializer.Selection = ("episode", stream, nil)
        let saved = try await loader.materialize([media]) { _, _ in }
        let url = try #require(saved.first?.url)
        #expect(try Data(contentsOf: url) == Data("audio".utf8))
        let containers = url.deletingLastPathComponent().deletingLastPathComponent()
        #expect(storage.isContainerActive(url))
        saved.first?.lease?.release()
        storage.discard([url])

        let parts: [RemoteMediaMaterializer.Selection] = (0..<6).map { i in
            ("P\(i)", .init(label: "MP4", kind: .video, format: .mp4, url: base.appending(path: "part/\(i)")), nil)
        }
        let downloaded = try await loader.materialize(parts) { _, _ in }
        #expect(downloaded.map(\.title) == parts.map(\.title))
        for (i, source) in downloaded.enumerated() {
            #expect(try Data(contentsOf: source.url) == Data([UInt8(i)]))
            source.lease?.release()
            storage.discard([source.url])
        }

        let mib = 1_048_576
        let direct = try await BuiltinMediaResolvers.resolveDirect(input: .init(url: base.appending(path: "large")),
                                                                    httpClient: client)
        let large = try #require(direct.items.first?.streams.first)
        let files = try await loader.materialize([("large", large, nil)]) { _, _ in }
        let file = try #require(files.first)
        let bytes = try Data(contentsOf: file.url, options: .mappedIfSafe)
        try #require(bytes.count == 16 * mib + 17)
        for i in 0...16 {
            let block = bytes[(i * mib)..<min((i + 1) * mib, bytes.count)]
            #expect(block == Data(repeating: UInt8(i), count: block.count))
        }
        file.lease?.release()
        storage.discard([file.url])

        for path in ["large-changed", "large-ignored"] {
            let invalid = ResolvedMediaStream(label: "MP4", kind: .video, format: .mp4,
                                              url: base.appending(path: path), byteCount: large.byteCount)
            await #expect(throws: MediaResolverError.self) {
                _ = try await loader.materialize([(path, invalid, nil)]) { _, _ in }
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: containers.path).isEmpty)

        let split = ResolvedMediaStream(label: "DASH", kind: .video, format: .mp4,
                                        url: base.appending(path: "video"), audioURL: base.appending(path: "audio"))
        let merged = try await loader.materialize([("DASH", split, nil)]) { _, _ in }
        let movie = try #require(merged.first)
        let asset = AVURLAsset(url: movie.url)
        #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
        #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: movie.url.deletingLastPathComponent().path) == ["DASH.mp4"])
        movie.lease?.release()
        storage.discard([movie.url])

        let missing = ResolvedMediaSubtitle(label: "missing", format: .srt, url: base.appending(path: "missing"))
        await #expect(throws: MediaResolverError.downloadFailed("HTTP 404")) {
            _ = try await loader.materialize([media, ("second", stream, missing)]) { _, _ in }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: containers.path).isEmpty)

        let pending = ResolvedMediaSubtitle(label: "pending", format: .srt, url: base.appending(path: "pending"))
        let task = Task { try await loader.materialize([media, ("third", stream, pending)]) { _, _ in } }
        defer { task.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: marker.path) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(storage.activeContainers().count == 2)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(storage.activeContainers().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: containers.path).isEmpty)
    }
}
