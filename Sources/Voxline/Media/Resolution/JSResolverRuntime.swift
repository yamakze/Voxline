import CryptoKit
import Foundation
@preconcurrency import JavaScriptCore
import os
import VoxlineCore

public struct ResolverHTTPRequest: Equatable, Sendable {
    public let url: URL
    public let method: String
    public let headers: [String: String]
    public let body: Data?
    public let followRedirects: Bool
    var headersOnly = false

    public init(url: URL, method: String = "GET", headers: [String: String] = [:],
                body: Data? = nil, followRedirects: Bool = true) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.followRedirects = followRedirects
    }
}

public struct ResolverHTTPResponse: Equatable, Sendable {
    public let status: Int
    public let url: URL
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, url: URL, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.url = url
        self.headers = headers
        self.body = body
    }

    public var text: String { String(decoding: body, as: UTF8.self) }
}

public protocol ResolverHTTPClient: Sendable {
    func send(_ request: ResolverHTTPRequest) async throws -> ResolverHTTPResponse
}

public struct URLSessionResolverHTTPClient: ResolverHTTPClient {
    public static let maxResponseBytes = 8 * 1_048_576
    private let session: URLSession

    public init(timeoutInterval: TimeInterval = 20) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeoutInterval
        configuration.timeoutIntervalForResource = timeoutInterval * 2
        // Pool connections without sharing cookies, credentials or cached responses across scripts.
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
    }

    public func send(_ request: ResolverHTTPRequest) async throws -> ResolverHTTPResponse {
        guard let scheme = request.url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw MediaResolverError.unsupportedScheme
        }
        var urlRequest = URLRequest(url: request.url, timeoutInterval: session.configuration.timeoutIntervalForRequest)
        urlRequest.httpMethod = request.method
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        urlRequest.httpBody = request.body
        let pending = OSAllocatedUnfairLock<URLSessionDataTask?>(initialState: nil)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: urlRequest)
                task.delegate = ResponseDelegate(request: request, continuation: continuation)
                pending.withLock { $0 = task }
                if Task.isCancelled { task.cancel() } else { task.resume() }
            }
        } onCancel: {
            pending.withLock { $0 }?.cancel()
        }
    }

    // URLSession's serial delegate queue owns the buffer. Append network chunks, never individual bytes.
    private final class ResponseDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let followRedirects: Bool
        let headersOnly: Bool
        var probeResponse: HTTPURLResponse?
        let continuation: CheckedContinuation<ResolverHTTPResponse, any Error>
        var data = Data()
        var tooLarge = false

        init(request: ResolverHTTPRequest, continuation: CheckedContinuation<ResolverHTTPResponse, any Error>) {
            followRedirects = request.followRedirects
            headersOnly = request.headersOnly
            self.continuation = continuation
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            // Some servers ignore Range and send the entire media file. Stop at its headers.
            if headersOnly, let http = response as? HTTPURLResponse {
                probeResponse = http
                completionHandler(.cancel)
                return
            }
            tooLarge = dataTask.originalRequest?.httpMethod != "HEAD" && response.expectedContentLength > maxResponseBytes
            completionHandler(tooLarge ? .cancel : .allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            guard chunk.count <= maxResponseBytes - data.count else {
                tooLarge = true
                dataTask.cancel()
                return
            }
            data.append(chunk)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            if tooLarge {
                continuation.resume(throwing: MediaResolverError.responseTooLarge)
            } else if let error, probeResponse == nil || (error as? URLError)?.code != .cancelled {
                if (error as? URLError)?.code == .cancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    continuation.resume(throwing: MediaResolverError.networkFailed(error.localizedDescription))
                }
            } else if let http = probeResponse ?? (task.response as? HTTPURLResponse), let url = http.url {
                var headers: [String: String] = [:]
                for (key, value) in http.allHeaderFields {
                    headers[String(describing: key).lowercased()] = String(describing: value)
                }
                continuation.resume(returning: ResolverHTTPResponse(status: http.statusCode, url: url,
                                                                     headers: headers, body: data))
            } else {
                continuation.resume(throwing: MediaResolverError.networkFailed("Non-HTTP response"))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            guard followRedirects,
                  let scheme = request.url?.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }
}

/// Runs single-file media resolver scripts in an isolated JavaScriptCore context per invocation.
public struct JSResolverRuntime: Sendable {
    let httpClient: any ResolverHTTPClient
    private let timeoutSeconds: Double

    public init(httpClient: any ResolverHTTPClient = URLSessionResolverHTTPClient(),
                timeoutSeconds: Double = 30) {
        self.httpClient = httpClient
        self.timeoutSeconds = timeoutSeconds
    }

    @concurrent public func inspectManifest(script: String) async throws -> MediaResolverManifest {
        try Task.checkCancellation()
        let vm = JSVirtualMachine()!
        let context = JSContext(virtualMachine: vm)!
        var jsError: String?
        context.exceptionHandler = { _, value in
            jsError = value?.toString() ?? "Unknown JS error"
        }
        installBootstrap(in: context)
        context.evaluateScript(script)
        try Task.checkCancellation()
        if let jsError { throw MediaResolverError.invalidScript(jsError) }
        return try registeredManifest(in: context)
    }

    public func resolve(script: String, input: MediaResolverInput,
                        settings: [String: String] = [:]) async throws -> ResolvedMediaCollection {
        guard let scheme = input.url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw MediaResolverError.unsupportedScheme
        }
        return try await execute(
            script: script,
            settings: settings,
            invocation: "__voxline_registered.resolve(__voxline_input, ctx)",
            input: ["url": input.url.absoluteString, "preferAudioOnly": input.preferAudioOnly]
        ) { value, manifest in
            try Self.parseCollection(from: value, manifest: manifest)
        }
    }

    /// Invokes a resolver's optional `resolveSubtitle(subtitle, ctx)` hook to fetch and convert
    /// site-specific caption payloads into standard SRT/VTT text on demand.
    public func resolveSubtitle(script: String, subtitle: ResolvedMediaSubtitle,
                                settings: [String: String] = [:]) async throws -> String {
        guard let scheme = subtitle.url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw MediaResolverError.unsupportedScheme
        }
        var payload: [String: Any] = [
            "label": subtitle.label,
            "format": subtitle.format.rawValue,
            "url": subtitle.url.absoluteString,
            "headers": subtitle.headers
        ]
        if let language = subtitle.language { payload["language"] = language }
        return try await execute(
            script: script,
            settings: settings,
            invocation: """
                (typeof __voxline_registered.resolveSubtitle === 'function'
                    ? __voxline_registered.resolveSubtitle(__voxline_input, ctx)
                    : Promise.reject(new Error('Resolver does not implement resolveSubtitle')))
                """,
            input: payload
        ) { value, _ in
            guard value.isString, let text = value.toString(),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SubtitleImportError.emptyFile
            }
            return text
        }
    }

    private func execute<Result: Sendable>(
        script: String,
        settings: [String: String],
        invocation: String,
        input: [String: Any],
        parse: @escaping @Sendable (JSValue, MediaResolverManifest) throws -> Result
    ) async throws -> Result {
        try Task.checkCancellation()
        let queue = DispatchQueue(label: "dev.voxline.js-resolver.\(UUID().uuidString)")
        let state = ExecutionState<Result>(queue: queue)
        let client = httpClient
        let timeout = timeoutSeconds
        let inputBox = UncheckedSendable(input)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard state.setContinuation(continuation) else { return }

                let timeoutTask = Task {
                    do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                    state.finish(.failure(MediaResolverError.scriptTimeout))
                }
                state.track(timeoutTask)

                queue.async {
                    guard !state.isFinished else { return }
                    let vm = JSVirtualMachine()!
                    let context = JSContext(virtualMachine: vm)!
                    state.retain(vm: vm, context: context)
                    context.exceptionHandler = { _, value in
                        state.finish(.failure(MediaResolverError.scriptFailed(value?.toString() ?? "JS exception")))
                    }
                    installBootstrap(in: context)
                    installBridge(in: context, queue: queue, client: client, state: state)
                    context.evaluateScript(script)
                    guard !state.isFinished else { return }

                    let manifest: MediaResolverManifest
                    do { manifest = try registeredManifest(in: context) }
                    catch { state.finish(.failure(error)); return }

                    let onSuccess: @convention(block) (JSValue) -> Void = { value in
                        do {
                            state.finish(.success(try parse(value, manifest)))
                        } catch {
                            state.finish(.failure(error))
                        }
                    }
                    let onFailure: @convention(block) (JSValue) -> Void = { value in
                        let message = value.forProperty("message")?.toString() ?? value.toString() ?? "Resolver error"
                        state.finish(.failure(MediaResolverError.scriptFailed(message)))
                    }
                    context.setObject(onSuccess, forKeyedSubscript: "__voxline_onSuccess" as NSString)
                    context.setObject(onFailure, forKeyedSubscript: "__voxline_onFailure" as NSString)
                    context.setObject(inputBox.value, forKeyedSubscript: "__voxline_input" as NSString)
                    context.setObject(settings, forKeyedSubscript: "__voxline_settings" as NSString)
                    context.evaluateScript("""
                        (function() {
                            try {
                                var ctx = __voxline_makeCtx(__voxline_settings);
                                Promise.resolve(\(invocation))
                                    .then(function(result) { __voxline_onSuccess(result); })
                                    .catch(function(err) { __voxline_onFailure(err); });
                            } catch (err) {
                                __voxline_onFailure(err);
                            }
                        })();
                        """)
                }
            }
        } onCancel: {
            state.finish(.failure(CancellationError()))
        }
    }

    private func registeredManifest(in context: JSContext) throws -> MediaResolverManifest {
        guard let registered = context.objectForKeyedSubscript("__voxline_registered"),
              !registered.isUndefined, !registered.isNull else {
            throw MediaResolverError.invalidScript(String(localized: "脚本未调用 defineResolver(...) 注册解析器。", bundle: voxlineLocalizationBundle))
        }
        guard let resolveFn = registered.forProperty("resolve"), !resolveFn.isUndefined,
              context.evaluateScript("typeof __voxline_registered.resolve === 'function'")?.toBool() == true else {
            throw MediaResolverError.invalidScript(String(localized: "解析器缺少 resolve(input, ctx) 函数。", bundle: voxlineLocalizationBundle))
        }
        return try parseManifest(from: registered)
    }

    private func installBootstrap(in context: JSContext) {
        let isChinese = voxlineLocalizationBundle.preferredLocalizations.first?.hasPrefix("zh") == true
        context.evaluateScript("""
            var __voxline_registered = null;
            function localized(zh, en) { return \(isChinese ? "zh" : "en"); }
            function defineResolver(def) {
                if (!def || typeof def !== 'object') {
                    throw new Error('defineResolver expects an object');
                }
                __voxline_registered = def;
                return def;
            }
            function __voxline_makeCtx(settings) {
                return {
                    settings: Object.freeze(Object.assign({}, settings || {})),
                    crypto: {
                        md5: function(s) { return __voxline_md5(String(s)); },
                        sha256: function(s) { return __voxline_sha256(String(s)); },
                        hmacSha256: function(key, s) { return __voxline_hmacSha256(String(key), String(s)); },
                        base64Encode: function(s) { return __voxline_b64Encode(String(s)); },
                        base64Decode: function(s) { return __voxline_b64Decode(String(s)); }
                    },
                    fetch: function(url, options) {
                        return new Promise(function(resolve, reject) {
                            __voxline_fetch(String(url), options || {}, function(res) {
                                res.text = function() { return Promise.resolve(res._body); };
                                res.json = function() {
                                    return new Promise(function(ok, fail) {
                                        try { ok(JSON.parse(res._body)); } catch (e) { fail(e); }
                                    });
                                };
                                resolve(res);
                            }, function(err) {
                                reject(new Error(String(err)));
                            });
                        });
                    }
                };
            }
            """)
    }

    private func installBridge<T: Sendable>(in context: JSContext, queue: DispatchQueue,
                                            client: any ResolverHTTPClient, state: ExecutionState<T>) {
        let md5Block: @convention(block) (String) -> String = { text in
            Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let sha256Block: @convention(block) (String) -> String = { text in
            SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let hmacBlock: @convention(block) (String, String) -> String = { key, text in
            let code = HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: Data(key.utf8)))
            return code.map { String(format: "%02x", $0) }.joined()
        }
        let b64EncodeBlock: @convention(block) (String) -> String = { text in
            Data(text.utf8).base64EncodedString()
        }
        let b64DecodeBlock: @convention(block) (String) -> String = { text in
            guard let data = Data(base64Encoded: text) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
        context.setObject(md5Block, forKeyedSubscript: "__voxline_md5" as NSString)
        context.setObject(sha256Block, forKeyedSubscript: "__voxline_sha256" as NSString)
        context.setObject(hmacBlock, forKeyedSubscript: "__voxline_hmacSha256" as NSString)
        context.setObject(b64EncodeBlock, forKeyedSubscript: "__voxline_b64Encode" as NSString)
        context.setObject(b64DecodeBlock, forKeyedSubscript: "__voxline_b64Decode" as NSString)

        let fetchBlock: @convention(block) (String, JSValue, JSValue, JSValue) -> Void = { urlString, options, resolveCallback, rejectCallback in
            guard let url = URL(string: urlString),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                rejectCallback.call(withArguments: ["Invalid HTTP(S) URL"])
                return
            }
            let opts = options.toDictionary() as? [String: Any] ?? [:]
            let method = (opts["method"] as? String)?.uppercased() ?? "GET"
            var headers: [String: String] = [:]
            if let rawHeaders = opts["headers"] as? [String: Any] {
                for (key, value) in rawHeaders { headers[key] = String(describing: value) }
            }
            let body: Data?
            if let bodyString = opts["body"] as? String {
                body = Data(bodyString.utf8)
            } else if let bodyObject = opts["body"], JSONSerialization.isValidJSONObject(bodyObject) {
                body = try? JSONSerialization.data(withJSONObject: bodyObject)
            } else {
                body = nil
            }
            let followRedirects = (opts["followRedirects"] as? Bool) ?? true
            // Pending promises need strong roots until their network callback runs on the JS queue.
            let callbacks = UncheckedSendable((resolveCallback, rejectCallback))

            let task = Task {
                do {
                    let response = try await client.send(ResolverHTTPRequest(
                        url: url, method: method, headers: headers, body: body, followRedirects: followRedirects
                    ))
                    queue.async {
                        guard !state.isFinished else { return }
                        let payload: [String: Any] = [
                            "status": response.status,
                            "ok": (200..<300).contains(response.status),
                            "url": response.url.absoluteString,
                            "headers": response.headers,
                            "_body": response.text
                        ]
                        callbacks.value.0.call(withArguments: [payload])
                    }
                } catch {
                    queue.async {
                        guard !state.isFinished else { return }
                        callbacks.value.1.call(withArguments: [error.localizedDescription])
                    }
                }
            }
            state.track(task)
        }
        context.setObject(fetchBlock, forKeyedSubscript: "__voxline_fetch" as NSString)
    }

    private func parseManifest(from object: JSValue) throws -> MediaResolverManifest {
        guard let dict = object.toDictionary() as? [String: Any] else {
            throw MediaResolverError.invalidManifest("Manifest must be an object")
        }
        let id = (dict["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = (dict["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let version = (dict["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let summary = (dict["summary"] as? String ?? dict["description"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let author = (dict["author"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hosts = (dict["hosts"] as? [Any])?.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty } ?? []
        let pathPatterns = (dict["pathPatterns"] as? [Any])?.compactMap { $0 as? String }.filter { !$0.isEmpty } ?? []
        var settings: [MediaResolverSettingField] = []
        if let rawSettings = dict["settings"] as? [[String: Any]] {
            for item in rawSettings {
                let key = (item["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let label = (item["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let placeholder = item["placeholder"] as? String
                let secret = item["secret"] as? Bool ?? false
                let required = item["required"] as? Bool ?? false
                let defaultValue = item["defaultValue"] as? String
                settings.append(MediaResolverSettingField(key: key, label: label, placeholder: placeholder,
                                                          secret: secret, required: required, defaultValue: defaultValue))
            }
        }
        let manifest = MediaResolverManifest(id: id, name: name, version: version,
                                             summary: summary?.isEmpty == true ? nil : summary,
                                             author: author?.isEmpty == true ? nil : author,
                                             hosts: hosts, pathPatterns: pathPatterns, settings: settings)
        try manifest.validate()
        return manifest
    }

    private static func parseCollection(from value: JSValue, manifest: MediaResolverManifest) throws -> ResolvedMediaCollection {
        guard let dict = value.toDictionary() as? [String: Any] else {
            throw MediaResolverError.emptyResult
        }
        let collectionTitle = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawItems: [[String: Any]]
        if let list = dict["items"] as? [[String: Any]] {
            rawItems = list
        } else if let streams = dict["streams"] as? [[String: Any]] {
            rawItems = [["title": collectionTitle ?? manifest.name, "streams": streams, "subtitles": dict["subtitles"] ?? []]]
        } else {
            throw MediaResolverError.emptyResult
        }
        var items: [ResolvedMediaItem] = []
        for rawItem in rawItems {
            let itemTitle = ((rawItem["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
                .flatMap { $0.isEmpty ? nil : $0 } ?? collectionTitle ?? manifest.name
            guard let rawStreams = rawItem["streams"] as? [[String: Any]], !rawStreams.isEmpty else { continue }
            var streams: [ResolvedMediaStream] = []
            for rawStream in rawStreams {
                guard let urlString = rawStream["url"] as? String,
                      let url = URL(string: urlString),
                      let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { continue }
                let rawFormat = (rawStream["format"] as? String)?.lowercased()
                let format: ResolvedMediaFormat
                if let rawFormat {
                    guard let parsed = ResolvedMediaFormat(rawValue: rawFormat) ?? ResolvedMediaFormat.from(pathExtension: rawFormat) else {
                        throw MediaResolverError.unsupportedMediaFormat(rawFormat)
                    }
                    format = parsed
                } else if let guessed = (rawStream["mimeType"] as? String).flatMap(ResolvedMediaFormat.from(mimeType:))
                            ?? ResolvedMediaFormat.from(pathExtension: url.pathExtension) {
                    format = guessed
                } else {
                    throw MediaResolverError.unsupportedMediaFormat(url.pathExtension.isEmpty ? "unknown" : url.pathExtension)
                }
                let kind: TaskMediaKind
                if let rawKind = (rawStream["kind"] as? String)?.lowercased(),
                   let parsedKind = TaskMediaKind(rawValue: rawKind) {
                    kind = parsedKind
                } else {
                    kind = format.defaultKind
                }
                let label = ((rawStream["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
                    .flatMap { $0.isEmpty ? nil : $0 } ?? format.rawValue.uppercased()
                var headers: [String: String] = [:]
                if let rawHeaders = rawStream["headers"] as? [String: Any] {
                    for (key, value) in rawHeaders { headers[key] = String(describing: value) }
                }
                let byteCount: Int64?
                if let number = rawStream["byteCount"] as? NSNumber, number.int64Value > 0 {
                    byteCount = number.int64Value
                } else {
                    byteCount = nil
                }
                var audioURL: URL?
                if let value = rawStream["audioURL"] {
                    guard format == .mp4, kind == .video, let text = value as? String, let audio = URL(string: text),
                          let scheme = audio.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
                        throw MediaResolverError.invalidURL
                    }
                    audioURL = audio
                }
                streams.append(ResolvedMediaStream(label: label, kind: kind, format: format,
                                                   url: url, headers: headers, byteCount: byteCount, audioURL: audioURL))
            }
            guard !streams.isEmpty else { continue }
            var subtitles: [ResolvedMediaSubtitle] = []
            if let rawSubs = rawItem["subtitles"] as? [[String: Any]] {
                for rawSub in rawSubs {
                    guard let urlString = rawSub["url"] as? String,
                          let url = URL(string: urlString),
                          let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { continue }
                    let rawFormat = (rawSub["format"] as? String)?.lowercased() ?? url.pathExtension.lowercased()
                    guard let format = SubtitleFileFormat(rawValue: rawFormat) else { continue }
                    let label = ((rawSub["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
                        .flatMap { $0.isEmpty ? nil : $0 } ?? format.rawValue.uppercased()
                    let language = (rawSub["language"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let usesTransform = (rawSub["transform"] as? Bool) ?? false
                    var headers: [String: String] = [:]
                    if let rawHeaders = rawSub["headers"] as? [String: Any] {
                        for (key, value) in rawHeaders { headers[key] = String(describing: value) }
                    }
                    subtitles.append(ResolvedMediaSubtitle(label: label, language: language?.isEmpty == true ? nil : language,
                                                           format: format, url: url, headers: headers,
                                                           usesResolverTransform: usesTransform))
                }
            }
            items.append(ResolvedMediaItem(title: itemTitle, streams: streams, subtitles: subtitles))
        }
        guard !items.isEmpty else { throw MediaResolverError.emptyResult }
        return ResolvedMediaCollection(resolverID: manifest.id, resolverName: manifest.name,
                                       title: collectionTitle?.isEmpty == true ? nil : collectionTitle, items: items)
    }

    private struct UncheckedSendable<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }

    private final class ExecutionState<ResultValue: Sendable>: @unchecked Sendable {
        private struct Storage {
            var finished = false
            var continuation: CheckedContinuation<ResultValue, any Error>?
            var tasks: [Task<Void, Never>] = []
            var vm: JSVirtualMachine?
            var context: JSContext?
        }
        private let queue: DispatchQueue
        private let lock = OSAllocatedUnfairLock(initialState: Storage())

        init(queue: DispatchQueue) { self.queue = queue }

        var isFinished: Bool { lock.withLock { $0.finished } }

        func setContinuation(_ continuation: CheckedContinuation<ResultValue, any Error>) -> Bool {
            let accepted = lock.withLock { state in
                guard !state.finished else { return false }
                state.continuation = continuation
                return true
            }
            if !accepted { continuation.resume(throwing: CancellationError()) }
            return accepted
        }

        func retain(vm: JSVirtualMachine, context: JSContext) {
            lock.withLock {
                $0.vm = vm
                $0.context = context
            }
        }

        func track(_ task: Task<Void, Never>) {
            let cancelImmediately = lock.withLock { state -> Bool in
                if state.finished { return true }
                state.tasks.append(task)
                return false
            }
            if cancelImmediately { task.cancel() }
        }

        func finish(_ result: Result<ResultValue, any Error>) {
            let (continuation, tasks, retained) = lock.withLock { state -> (CheckedContinuation<ResultValue, any Error>?, [Task<Void, Never>], (JSVirtualMachine?, JSContext?)) in
                guard !state.finished else { return (nil, [], (nil, nil)) }
                state.finished = true
                let cont = state.continuation
                state.continuation = nil
                let tracked = state.tasks
                state.tasks.removeAll()
                let jsObjects = (state.vm, state.context)
                state.context = nil
                state.vm = nil
                return (cont, tracked, jsObjects)
            }
            for task in tasks { task.cancel() }
            if retained.0 != nil || retained.1 != nil {
                queue.async { _ = retained }
            }
            continuation?.resume(with: result)
        }
    }
}
