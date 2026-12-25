import Foundation
import Synchronization
import Testing
import VoxlineCore
@testable import VoxlineTranslation

@Suite("OpenAI compatible subtitle translation", .serialized)
struct SubtitleTranslationTests {
    private func cues(count: Int = 4, text: String = "Put it down.") throws -> [SubtitleCue] {
        try (0..<count).map { index in
            try SubtitleCue(id: UUID(), startMilliseconds: Int64(index * 2000), endMilliseconds: Int64(index * 2000 + 1000), sourceText: text)
        }
    }
    private func response(_ content: String, finish: String = "stop") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["choices": [["index": 0, "finish_reason": finish,
            "message": ["role": "assistant", "content": content]]]])
    }
    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationStubProtocol.self]
        return URLSession(configuration: configuration)
    }

    @Test func remoteClientRejectsNativeEngineBeforeNetworkAccess() async throws {
        let cues = try cues(count: 1)
        let settings = try TranslationSettings(appleSourceLanguage: "en", targetLanguage: "zh-Hans")
        let request = try SubtitleTranslationRequest(inputs: cues.map(TranslationBatchInput.init), cues: cues)
        await #expect(throws: SubtitleTranslationError.invalidRequest) {
            try await OpenAICompatibleTranslationClient(session: session()).translate(settings: settings, apiKey: "test", request: request)
        }
    }

    @Test func completeIDsRejectMissingDuplicateExtraBlankButAllowExtraFields() throws {
        let cues = try cues(count: 2)
        let valid = cues.map { ["id": $0.id.uuidString, "text": "保留 <think>示例</think> 和 ``` 。"] }
        func parse(_ values: [[String: String]], rootExtra: Bool = false) throws -> [TranslationBatchOutput] {
            var root: [String: Any] = ["translations": values]
            if rootExtra { root["timestamps"] = [] }
            let content = String(data: try JSONSerialization.data(withJSONObject: root), encoding: .utf8)!
            return try OpenAICompatibleTranslationClient.parseResponse(response(content), expectedIDs: cues.map(\.id))
        }
        #expect(try parse(valid).first?.text == valid.first?["text"])
        #expect(try parse(valid.reversed()).map(\.cueID) == cues.reversed().map(\.id))
        for invalid in [Array(valid.dropLast()), [valid[0], valid[0]], valid + [["id": UUID().uuidString, "text": "多余"]],
                        [valid[0], ["id": cues[1].id.uuidString, "text": " "]]] {
            #expect(throws: SubtitleTranslationError.invalidTranslationResult) { try parse(invalid) }
        }
        #expect(try parse(valid, rootExtra: true).count == 2)
        #expect(try parse([valid[0], ["id": cues[1].id.uuidString, "text": "第二条", "notes": "context"]]).count == 2)
        let wrapped = "```json\n" + String(decoding: try JSONSerialization.data(withJSONObject: ["translations": valid, "notes": "extra"]), as: UTF8.self) + "\n```"
        #expect(try OpenAICompatibleTranslationClient.parseResponse(response(wrapped), expectedIDs: cues.map(\.id)).count == 2)
        #expect(try OpenAICompatibleTranslationClient.parseResponse(response("结果：\n" + wrapped + "\n以上为译文。"), expectedIDs: cues.map(\.id)).count == 2)
        #expect(throws: SubtitleTranslationError.invalidTranslationResult) {
            try OpenAICompatibleTranslationClient.parseResponse(response(wrapped + "\n" + wrapped), expectedIDs: cues.map(\.id))
        }
        #expect(throws: SubtitleTranslationError.invalidTranslationResult) {
            try OpenAICompatibleTranslationClient.parseResponse(response(String(wrapped.dropLast(3))), expectedIDs: cues.map(\.id))
        }
        #expect(throws: SubtitleTranslationError.invalidTranslationResult) {
            try OpenAICompatibleTranslationClient.parseResponse(response("```json\n{}\n```"), expectedIDs: cues.map(\.id))
        }
        #expect(throws: SubtitleTranslationError.incompleteResponse("length")) {
            try OpenAICompatibleTranslationClient.parseResponse(response("{}", finish: "length"), expectedIDs: cues.map(\.id))
        }
    }

    @Test func batchesRespectUTF8CapacityAndKeepNeighboringContext() throws {
        let cues = try cues(count: 65)
        let batches = try SubtitleTranslationBatchPlanner.batches(cues: cues, pendingIDs: cues.map(\.id), targetLanguage: "zh-Hans")
        #expect(batches.map(\.count) == [30, 30, 5])
        #expect(batches.flatMap { $0 } == cues.map(\.id))
        let request = try SubtitleTranslationRequest(inputs: cues[30..<60].map(TranslationBatchInput.init), cues: cues)
        #expect(request.contextBefore.map(\.id) == cues[28..<30].map(\.id))
        #expect(request.contextAfter.map(\.id) == cues[60..<62].map(\.id))
        let long = try self.cues(count: 11, text: String(repeating: "中", count: 550))
        let bounded = try SubtitleTranslationBatchPlanner.batches(cues: long, pendingIDs: long.map(\.id), targetLanguage: "zh-Hans")
        #expect(bounded.count > 1)
        for ids in bounded {
            let request = try SubtitleTranslationRequest(inputs: long.filter { ids.contains($0.id) }.map(TranslationBatchInput.init), cues: long)
            #expect(try request.payload(targetLanguage: "zh-Hans").count <= SubtitleTranslationBatchPlanner.maximumPayloadBytes)
        }
        // JSON escaping and noncontiguous selections must count the exact neighboring context.
        let escaped = try self.cues(count: 21, text: String(repeating: "\"中👩🏽‍💻\" \\ / \n\t", count: 50))
        let pendingIDs = escaped.enumerated().filter { $0.offset.isMultiple(of: 2) }.map { $0.element.id }
        let selectedBatches = try SubtitleTranslationBatchPlanner.batches(cues: escaped, pendingIDs: pendingIDs,
            targetLanguage: "Chinese \"中文\"", batchSize: 50)
        #expect(selectedBatches.count > 1)
        #expect(selectedBatches.flatMap { $0 } == pendingIDs)
        for ids in selectedBatches {
            let request = try SubtitleTranslationRequest(inputs: escaped.filter { ids.contains($0.id) }.map(TranslationBatchInput.init), cues: escaped)
            #expect(try request.payload(targetLanguage: "Chinese \"中文\"").count <= SubtitleTranslationBatchPlanner.maximumPayloadBytes)
        }
        let oversized = try self.cues(count: 1, text: String(repeating: "中", count: 6_000))
        #expect(throws: SubtitleTranslationError.requestTooLarge) {
            try SubtitleTranslationBatchPlanner.batches(cues: oversized, pendingIDs: oversized.map(\.id), targetLanguage: "zh-Hans")
        }
    }

    @Test func sparseSelectionIncludesLocalReadOnlyNeighbors() throws {
        let lines = try cues(count: 42, text: "Dialogue")
        let selected = [lines[1], lines[20], lines[40]]
        let request = try SubtitleTranslationRequest(inputs: selected.map(TranslationBatchInput.init), cues: lines)
        let body = try #require(JSONSerialization.jsonObject(with: request.payload(targetLanguage: "zh")) as? [String: Any])
        let gaps = try #require(body["contextGaps"] as? [[String: Any]])
        let ids = try gaps.map { gap in try #require(gap["context"] as? [[String: Any]]).compactMap { $0["id"] as? String } }
        #expect(ids == [[2, 3, 18, 19], [21, 22, 38, 39]].map { group in group.map { lines[$0].id.uuidString } })
    }

    @Test func sparseBatchSplitsOnlyWhenFullContextExceedsBudget() throws {
        var lines = try cues(count: 5, text: "x")
        let ids = [lines[0].id, lines[2].id, lines[4].id]
        let inputs = [lines[0], lines[2], lines[4]].map(TranslationBatchInput.init)
        let base = try SubtitleTranslationRequest(inputs: inputs, cues: lines)
        let spare = try SubtitleTranslationBatchPlanner.maximumPayloadBytes - base.payload(targetLanguage: "zh").count
        for extra in 0...1 {
            lines[3] = try SubtitleCue(id: lines[3].id, startMilliseconds: 6000, endMilliseconds: 7000,
                                       sourceText: String(repeating: "x", count: 1 + spare + extra))
            let batches = try SubtitleTranslationBatchPlanner.batches(cues: lines, pendingIDs: ids, targetLanguage: "zh")
            #expect(batches == (extra == 0 ? [ids] : [[ids[0], ids[1]], [ids[2]]]))
        }
    }

    @Test func payloadDropsContextAtTheExactByteLimit() throws {
        let sample = try cues(count: 1, text: "x")
        let base = try SubtitleTranslationRequest(inputs: sample.map(TranslationBatchInput.init), cues: sample)
        let size = try base.payload(targetLanguage: "zh").count
        let limit = SubtitleTranslationBatchPlanner.maximumPayloadBytes
        let text = String(repeating: "x", count: limit - size + 1)
        let lines = try cues(count: 3, text: text)
        #expect(try SubtitleTranslationBatchPlanner.batches(cues: lines, pendingIDs: [lines[1].id],
                                                            targetLanguage: "zh") == [[lines[1].id]])
        let request = try SubtitleTranslationRequest(inputs: [TranslationBatchInput(lines[1])], cues: lines)
        let payload = try request.payload(targetLanguage: "zh")
        #expect(payload.count == limit)
        let body = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect((body["contextBefore"] as? [Any])?.isEmpty == true)
        #expect((body["contextAfter"] as? [Any])?.isEmpty == true)
        #expect((body["subtitles"] as? [[String: Any]])?.first?["text"] as? String == text)
    }

    @Test func configurableCountRespectsCapacityAndRejectsInvalidOrOversizedClientInput() async throws {
        let cues = try cues(count: 65)
        for (limit, counts) in [(1, Array(repeating: 1, count: 65)), (7, Array(repeating: 7, count: 9) + [2]), (50, [50, 15])] {
            let batches = try SubtitleTranslationBatchPlanner.batches(cues: cues, pendingIDs: cues.map(\.id), targetLanguage: "zh", batchSize: limit)
            #expect(batches.map(\.count) == counts)
            #expect(batches.flatMap { $0 } == cues.map(\.id))
        }
        #expect(throws: DomainValidationError.invalidTranslationBatchSize) {
            try SubtitleTranslationBatchPlanner.batches(cues: cues, pendingIDs: cues.map(\.id), targetLanguage: "zh", batchSize: 0)
        }
        let long = try self.cues(count: 11, text: String(repeating: "中", count: 550))
        let bounded = try SubtitleTranslationBatchPlanner.batches(cues: long, pendingIDs: long.map(\.id), targetLanguage: "zh", batchSize: 100)
        #expect(bounded.count > 1)
        let input = try SubtitleTranslationRequest(inputs: cues.prefix(3).map(TranslationBatchInput.init), cues: cues)
        let settings = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!, modelID: "test", targetLanguage: "zh", batchSize: 2)
        let connection = session()
        defer { connection.invalidateAndCancel() }
        TranslationStubProtocol.handler.withLock { $0 = { _ in
            Issue.record("Oversized input must fail before sending HTTP")
            throw URLError(.badURL)
        } }
        let oversized = try self.cues(count: 1, text: String(repeating: "中", count: 6_000))
        let single = try SubtitleTranslationRequest(inputs: oversized.map(TranslationBatchInput.init), cues: oversized)
        for request in [input, single] {
            await #expect(throws: SubtitleTranslationError.requestTooLarge) {
                try await OpenAICompatibleTranslationClient(session: connection).translate(settings: settings, apiKey: "test-only", request: request)
            }
        }
    }

    @Test func actualHTTPBodyUsesFrozenSettingsAndNoTimestamps() async throws {
        let cues = try cues(count: 2)
        let input = try SubtitleTranslationRequest(inputs: cues.map(TranslationBatchInput.init), cues: cues)
        let settings = try TranslationSettings(baseURL: URL(string: "https://test.example/v1/?api-version=2026-01")!, modelID: "chosen-model", targetLanguage: "zh-Hans", batchSize: 2, systemPrompt: "Use concise Simplified Chinese and retain names.")
        let json = try response(String(data: JSONSerialization.data(withJSONObject: ["translations": cues.map { ["id": $0.id.uuidString, "text": "放下它。"] }]), encoding: .utf8)!)
        TranslationStubProtocol.handler.withLock { $0 = { request in
            #expect(request.url?.path == "/v1/chat/completions")
            #expect(request.url?.query == "api-version=2026-01")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-only-secret")
            let bodyData: Data
            if let data = request.httpBody { bodyData = data }
            else {
                // URLSession presents the request body as a stream to URLProtocol on macOS.
                let stream = try #require(request.httpBodyStream)
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count >= 0 else { throw URLError(.cannotDecodeRawData) }
                    if count == 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
                bodyData = data
            }
            let body = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
            #expect(body["model"] as? String == settings.api?.modelID)
            let messages = try #require(body["messages"] as? [[String: String]])
            #expect(messages[0]["role"] == "system")
            let instructions = try #require(messages[0]["content"])
            #expect(instructions.hasPrefix(try #require(settings.api).systemPrompt + "\n"))
            #expect(instructions.contains("Include every subtitles ID exactly once"))
            let payload = try #require(try JSONSerialization.jsonObject(with: Data(messages[1]["content"]!.utf8)) as? [String: Any])
            #expect(payload["targetLanguage"] as? String == settings.targetLanguage)
            let subtitles = try #require(payload["subtitles"] as? [[String: Any]])
            #expect(subtitles.count == 2)
            #expect(subtitles.allSatisfy { Set($0.keys) == ["id", "text", "durationSec"] })
            #expect(subtitles.allSatisfy { ($0["durationSec"] as? Double) == 1.0 })
            return (200, [:], json)
        } }
        let connection = session()
        defer { connection.invalidateAndCancel() }
        let outputs = try await OpenAICompatibleTranslationClient(session: connection).translate(settings: settings, apiKey: "test-only-secret", request: input)
        #expect(outputs.count == 2)
        #expect(cues.allSatisfy { $0.sourceText == "Put it down." && $0.translation == .pending })
    }

    @Test func retryAfterAndBackoffDistinguishTemporaryFailures() {
        let now = Date(timeIntervalSince1970: 1445412480)
        #expect(SubtitleTranslationError.rateLimited(retryAfter: "120").retryDelay(attempt: 1, now: now, jitter: 0) == 120)
        #expect(SubtitleTranslationError.temporarilyUnavailable(statusCode: 503, retryAfter: "Wed, 21 Oct 2015 07:30:00 GMT")
            .retryDelay(attempt: 1, now: now, jitter: 0) == 120)
        #expect(SubtitleTranslationError.rateLimited(retryAfter: "Wed, 21 Oct 2015 07:27:00 GMT")
            .retryDelay(attempt: 1, now: now, jitter: 0) == 0)
        for (attempt, delay) in [(1, 5.0), (2, 15.0), (3, 45.0)] {
            #expect(SubtitleTranslationError.temporarilyUnavailable(statusCode: 503, retryAfter: "invalid")
                .retryDelay(attempt: attempt, now: now, jitter: 0) == delay)
            #expect(SubtitleTranslationError.timeout.retryDelay(attempt: attempt, jitter: 1) == delay * 1.2)
        }
        for error in [SubtitleTranslationError.authenticationFailed, .invalidTranslationResult, .httpFailure(400), .connectionFailed] {
            #expect(error.retryDelay(attempt: 1, jitter: 0) == nil)
        }
    }

    @Test func HTTPFailuresAndTimeoutAreExplicitWithoutLeakingResponseBody() async throws {
        let cues = try cues(count: 1)
        let input = try SubtitleTranslationRequest(inputs: cues.map(TranslationBatchInput.init), cues: cues)
        let settings = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!, modelID: "chosen", targetLanguage: "zh")
        let connection = session()
        defer { connection.invalidateAndCancel() }
        let client = OpenAICompatibleTranslationClient(session: connection)
        for (status, expected) in [(401, SubtitleTranslationError.authenticationFailed), (403, .authenticationFailed),
            (429, .rateLimited(retryAfter: "10")), (500, .temporarilyUnavailable(statusCode: 500, retryAfter: "10")), (503, .temporarilyUnavailable(statusCode: 503, retryAfter: "10"))] {
            TranslationStubProtocol.handler.withLock { $0 = { _ in (status, ["Retry-After": "10"], Data("sensitive-upstream-message".utf8)) } }
            await #expect(throws: expected) { try await client.translate(settings: settings, apiKey: "secret", request: input) }
            #expect(!expected.localizedDescription.contains("sensitive-upstream-message"))
        }
        TranslationStubProtocol.handler.withLock { $0 = { _ in throw URLError(.timedOut) } }
        await #expect(throws: SubtitleTranslationError.timeout) { try await client.translate(settings: settings, apiKey: "secret", request: input) }
        TranslationStubProtocol.handler.withLock { $0 = { _ in throw URLError(.cancelled) } }
        await #expect(throws: CancellationError.self) { try await client.translate(settings: settings, apiKey: "secret", request: input) }
    }

    @Test func reasoningTagsAreStrippedAndJSONObjectFormatBriefAndPolishPayloadWork() async throws {
        var cues = try (0..<4).map { index -> SubtitleCue in
            try SubtitleCue(id: UUID(), startMilliseconds: Int64(index * 2000),
                            endMilliseconds: Int64(index * 2000 + 1500),
                            sourceText: "Cue \(index)", speaker: index.isMultiple(of: 2) ? "Speaker 1" : "Speaker 2")
        }
        cues[0].translation = .succeeded(text: "前一句译文", sourceRevision: 1)
        cues[1].translation = .succeeded(text: "需要润色的草稿", sourceRevision: 1)
        let brief = TranslationBrief(synopsis: "Tech podcast", styleNotes: "Natural",
                                     glossary: [.init(source: "Cue", target: "字幕")])
        let request = try SubtitleTranslationRequest(inputs: [TranslationBatchInput(cues[1])], cues: cues,
                                                     brief: brief, mode: .polish)
        #expect(request.contextBefore.first?.translation == "前一句译文")
        #expect(request.contextBefore.first?.speaker == "Speaker 1")
        #expect(request.contextAfter.first?.translation == nil)
        #expect(request.targets.first?.draft == "需要润色的草稿")
        let hints = try #require(request.targets.first?.issues)
        #expect(hints == [SubtitleQualityIssue.missingNumber.promptHint,
                          SubtitleQualityIssue.missingGlossaryTerm(source: "Cue", expected: "字幕").promptHint])

        let settings = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!, modelID: "deepseek-r1",
            targetLanguage: "zh-Hans", batchSize: 10, useJSONObjectFormat: true, enableContextBrief: true)
        let thinkPayload = "<think>Check glossary and pacing.</think>\n" +
            String(decoding: try JSONSerialization.data(withJSONObject: [
                "translations": [["id": cues[1].id.uuidString, "text": "润色后的译文"]]
            ]), as: UTF8.self)
        let reply = try response(thinkPayload)

        TranslationStubProtocol.handler.withLock { $0 = { req in
            let bodyData = try Self.readBody(req)
            let body = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
            #expect((body["response_format"] as? [String: String])?["type"] == "json_object")
            let messages = try #require(body["messages"] as? [[String: String]])
            #expect(messages[0]["content"]?.contains("reflection critique-and-polish") == true)
            let userPayload = try #require(try JSONSerialization.jsonObject(with: Data(messages[1]["content"]!.utf8)) as? [String: Any])
            #expect((userPayload["brief"] as? [String: Any])?["synopsis"] as? String == "Tech podcast")
            let subs = try #require(userPayload["subtitles"] as? [[String: Any]])
            #expect(subs[0]["draft"] as? String == "需要润色的草稿")
            #expect(subs[0]["speaker"] as? String == "Speaker 2")
            #expect(subs[0]["issues"] as? [String] == hints)
            let before = try #require(userPayload["contextBefore"] as? [[String: Any]])
            #expect(before[0]["translation"] as? String == "前一句译文")
            return (200, [:], reply)
        } }
        let connection = session()
        defer { connection.invalidateAndCancel() }
        let outputs = try await OpenAICompatibleTranslationClient(session: connection)
            .translate(settings: settings, apiKey: "secret", request: request)
        #expect(outputs == [.init(cueID: cues[1].id, text: "润色后的译文")])
    }

    @Test func generateBriefStripsThinkBlocksDeduplicatesGlossaryAndCapsEntries() async throws {
        let cues = try (0..<3).map { index in
            try SubtitleCue(id: UUID(), startMilliseconds: Int64(index * 1000), endMilliseconds: Int64(index * 1000 + 800),
                            sourceText: "WhisperKit and Voxline line \(index)", speaker: "Host")
        }
        let settings = try TranslationSettings(baseURL: URL(string: "https://test.example/v1")!, modelID: "gpt-4o",
            targetLanguage: "zh-Hans", useJSONObjectFormat: false, enableContextBrief: true)
        var rawGlossary: [[String: String]] = [
            ["source": "Voxline", "target": "Voxline"],
            ["source": "voxline", "target": "DuplicateShouldBeDropped"],
            ["source": "  ", "target": "Ignored"]
        ]
        for idx in 1...45 { rawGlossary.append(["source": "Term\(idx)", "target": "术语\(idx)"]) }
        let briefJSON = String(decoding: try JSONSerialization.data(withJSONObject: [
            "synopsis": "Demo of local transcription.",
            "styleNotes": "Keep product names untranslated.",
            "glossary": rawGlossary
        ]), as: UTF8.self)
        let reply = try response("<think>extracting terms</think>\n```json\n\(briefJSON)\n```")

        TranslationStubProtocol.handler.withLock { $0 = { req in
            let bodyData = try Self.readBody(req)
            let body = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
            #expect(body["response_format"] == nil)
            let messages = try #require(body["messages"] as? [[String: String]])
            #expect(messages[1]["content"]?.contains("Host: WhisperKit") == true)
            return (200, [:], reply)
        } }
        let connection = session()
        defer { connection.invalidateAndCancel() }
        let brief = try await OpenAICompatibleTranslationClient(session: connection)
            .generateBrief(settings: settings, apiKey: "secret", cues: cues)
        #expect(brief.synopsis == "Demo of local transcription.")
        #expect(brief.styleNotes == "Keep product names untranslated.")
        #expect(brief.glossary.count == 40)
        #expect(brief.glossary.first == .init(source: "Voxline", target: "Voxline"))
    }

    private static func readBody(_ request: URLRequest) throws -> Data {
        if let data = request.httpBody { return data }
        let stream = try #require(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { throw URLError(.cannotDecodeRawData) }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXLINE_TRANSLATION_SERVICE_FILE"] != nil &&
        ProcessInfo.processInfo.environment["VOXLINE_TRANSLATION_API_KEY"] != nil))
    func realConfiguredServiceTranslatesSubtitleIDs() async throws {
        struct Service: Decodable { let id: UUID; let baseURL: URL; let modelID: String }
        let path = try #require(ProcessInfo.processInfo.environment["VOXLINE_TRANSLATION_SERVICE_FILE"])
        let services = try JSONDecoder().decode([Service].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let service = try #require(services.first)
        let apiKey = try #require(ProcessInfo.processInfo.environment["VOXLINE_TRANSLATION_API_KEY"])
        let cues = try ["Freeze!", "Oh hi.", "Put it down.", "The book?"].enumerated().map { index, text in
            try SubtitleCue(id: UUID(), startMilliseconds: Int64(index * 2000), endMilliseconds: Int64(index * 2000 + 1000), sourceText: text)
        }
        let settings = try TranslationSettings(baseURL: service.baseURL, modelID: service.modelID, targetLanguage: "zh-Hans", serviceID: service.id)
        let input = try SubtitleTranslationRequest(inputs: cues.map(TranslationBatchInput.init), cues: cues)
        let output = try await OpenAICompatibleTranslationClient().translate(settings: settings, apiKey: apiKey, request: input)
        #expect(Set(output.map(\.cueID)) == Set(cues.map(\.id)))
        #expect(output.allSatisfy { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        #expect(output.contains { result in cues.contains { $0.id == result.cueID && $0.sourceText != result.text } })
        struct Artifact: Encodable { let settings: TranslationSettings; let source: [SubtitleCue]; let outputs: [TranslationBatchOutput] }
        let root = URL(fileURLWithPath: "tmp/translation-validation", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(Artifact(settings: settings, source: cues, outputs: output)).write(to: root.appendingPathComponent("real-service.json"), options: .atomic)
        print("Real configured translation: \(output.count) IDs verified; credential excluded from artifact.")
    }
}

private final class TranslationStubProtocol: URLProtocol, @unchecked Sendable {
    static let handler = Mutex<(@Sendable (URLRequest) throws -> (Int, [String: String], Data))?>(nil)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let action = try Self.handler.withLock { try #require($0) }
            let (code, headers, data) = try action(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
