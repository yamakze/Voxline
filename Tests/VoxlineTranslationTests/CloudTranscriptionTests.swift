import AVFoundation
import Foundation
import Synchronization
import Testing
import VoxlineCore
import VoxlineMedia
@testable import VoxlineTranslation

@Suite("Cloud transcription protocol", .serialized)
struct CloudTranscriptionTests {
    @MainActor @Test func throttledUploadsRecoverGraduallyWithinTheirServiceLimit() {
        let scope = CloudRequestScope()
        let id = UUID()
        scope.throttle(id, seconds: 0)
        #expect(scope.uploadLimit(for: id, maximum: 4) == 1)
        #expect(scope.uploadLimit(for: UUID(), maximum: 4) == 4)
        for _ in 0..<4 { scope.uploaded(id) }
        #expect(scope.uploadLimit(for: id, maximum: 4) == 2)
        for _ in 0..<12 { scope.uploaded(id) }
        #expect(scope.uploadLimit(for: id, maximum: 2) == 2)
        #expect(scope.uploadLimit(for: id, maximum: 4) == 4)
    }

    private func settings(modelID: String = "whisper-1", baseURL: URL = URL(string: "https://asr.example/v1")!) throws -> TranscriptionSettings {
        try CloudTranscriptionServiceConfig(name: "ASR", baseURL: baseURL, modelID: modelID).settings(languageCode: "en")
    }
    private func rawEncoder() -> @Sendable (TranscriptionAudio) throws -> CloudEncodedAudio {
        { CloudEncodedAudio(data: try Data(contentsOf: $0.localURL), filename: "audio.wav", contentType: "audio/wav") }
    }
    private func padShortAudio() -> @Sendable (TranscriptionAudio) throws -> Data {
        { try TranscriptionAudioUpload.pcm16($0, minimumDurationMilliseconds: 1_000) }
    }
    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ASRStubProtocol.self]
        return URLSession(configuration: config)
    }

    @Test(arguments: ["whisper-1", "whisper-large-v3-turbo", "custom-asr-model"])
    func verboseResultKeepsAbsoluteTimesAndCommitsThroughExistingSegmenter(modelID: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let audioURL = root.appendingPathComponent("private-source.wav")
        try Data("RIFF test upload bytes".utf8).write(to: audioURL)
        let audio = try TranscriptionAudio(localURL: audioURL, sourceStartMilliseconds: 120_000, durationMilliseconds: 2000)
        let settings = try settings(modelID: modelID, baseURL: URL(string: "http://127.0.0.1:8181/proxy/v1/?api-version=2026-01&route=asr")!)
        ASRStubProtocol.response.withLock { $0 = (200, Data(#"{"text":"Hello.","segments":[{"start":0.25,"end":1.5,"text":"Hello.","avg_logprob":-0.1}]}"#.utf8)) }
        let session = session()
        defer { session.invalidateAndCancel() }
        let provider = try OpenAITranscriptionProvider(settings: settings, apiKey: { "test-only-key" }, encodeAudio: rawEncoder(), session: session, evidenceDirectory: root)
        let evidence = try await provider.transcribe(audio: audio)
        #expect(evidence.outcome == .completed)
        #expect(evidence.segments.first?.startSeconds == 120.25)
        #expect(evidence.segments.first?.endSeconds == 121.5)
        #expect(evidence.segments.first?.words == nil)
        #expect(evidence.segments.first?.timingSource == .service)
        #expect(evidence.segments.first?.averageLogProbability == -0.1)
        let result = try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: 122_000)
        #expect(result.cues.first?.startMilliseconds == 120_250)
        #expect(result.cues.first?.sourceText == "Hello.")
        let request = try #require(ASRStubProtocol.lastRequest.withLock { $0 })
        #expect(request.url?.path == "/proxy/v1/audio/transcriptions")
        #expect(request.url?.host == "127.0.0.1" && request.url?.port == 8181)
        #expect(request.url?.query == "api-version=2026-01&route=asr")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-only-key")
        #expect(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
        let files = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        #expect(files.contains { $0.hasSuffix(".json") })
    }

    @Test(arguments: [CloudTranscriptionProtocol.audioTranscriptions, .qwenDashScope])
    func completedRecognitionSurvivesUnavailableDiagnosticCache(protocolKind: CloudTranscriptionProtocol) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let audioURL = root.appendingPathComponent("input.wav")
        try Data("RIFF".utf8).write(to: audioURL)
        let audio = try TranscriptionAudio(localURL: audioURL, sourceStartMilliseconds: 0, durationMilliseconds: 2000)
        let config = try CloudTranscriptionServiceConfig(name: "ASR", baseURL: URL(string: "https://asr.example/v1")!,
            modelID: "test", protocolKind: protocolKind).settings(languageCode: "en")
        let session = session()
        defer { session.invalidateAndCancel() }
        let response = protocolKind == .audioTranscriptions
            ? #"{"text":"Hello.","segments":[{"start":0.25,"end":1.5,"text":"Hello."}]}"#
            : #"{"output":{"choices":[{"finish_reason":"stop","message":{"content":[{"text":"Hello."}]}}]}}"#
        ASRStubProtocol.response.withLock { $0 = (200, Data(response.utf8)) }
        let provider: any TranscriptionProvider
        if protocolKind == .audioTranscriptions {
            provider = try OpenAITranscriptionProvider(settings: config, apiKey: { "" }, encodeAudio: rawEncoder(), session: session, evidenceDirectory: audioURL)
        } else {
            provider = try AudioChatTranscriptionProvider(settings: config, apiKey: { "" }, padShortAudio: { _ in Data() },
                session: session, evidenceDirectory: audioURL)
        }
        let evidence = try await provider.transcribe(audio: audio, context: .empty)
        #expect(evidence.outcome == .completed)
        let result = try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: 2000)
        #expect(result.cues.map(\.sourceText) == ["Hello."])
    }

    @Test func transientHTTPRetriesAreBoundedAndKeepEvidencePrivate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("input.wav")
        try Data("audio".utf8).write(to: url)
        let audio = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 0, durationMilliseconds: 1000)
        let session = session()
        defer { session.invalidateAndCancel() }
        ASRStubProtocol.response.withLock { $0 = (503, Data("private-upstream-value".utf8)) }
        ASRStubProtocol.count.withLock { $0 = 0 }
        let provider = try OpenAITranscriptionProvider(settings: settings(), apiKey: { "" }, encodeAudio: rawEncoder(), session: session, evidenceDirectory: root)
        do { _ = try await provider.transcribe(audio: audio); Issue.record("Expected failure") }
        catch let error as TranscriptionFailure {
            #expect(error.evidence.outcome == .failed)
            #expect(error.localizedDescription.contains("503"))
            #expect(!error.localizedDescription.contains("private-upstream-value"))
            #expect(error.evidenceURL != nil)
        }
        #expect(ASRStubProtocol.count.withLock { $0 } == 4)
        ASRStubProtocol.response.withLock { $0.0 = 401 }
        await #expect(throws: TranscriptionFailure.self) { try await provider.transcribe(audio: audio) }
        #expect(ASRStubProtocol.count.withLock { $0 } == 5)
        ASRStubProtocol.response.withLock { $0 = (200, Data(#"{"text":"Unaligned text","segments":[]}"#.utf8)) }
        do { _ = try await provider.transcribe(audio: audio); Issue.record("Missing timestamps accepted") }
        catch let error as TranscriptionFailure {
            #expect(error.evidence.outcome == .failed)
            #expect(error.evidence.partialDecodedText == "Unaligned text")
        }
    }

    @Test @MainActor func retryAfterServiceEditDoesNotUploadToStaleEndpoint() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = TestCredentialVault()
        let store = CloudTranscriptionServiceStore(storageURL: root.appendingPathComponent("services.json"), vault: vault, autoLoad: false)
        let service = CloudTranscriptionServiceConfig(name: "Speech", baseURL: URL(string: "https://asr.example/v1")!,
            modelID: "test", protocolKind: .geminiAudioChat)
        try await store.addOrUpdate(service, apiKey: "first")
        let settings = try service.settings()
        let url = root.appendingPathComponent("audio.wav")
        try Data("audio".utf8).write(to: url)
        let audio = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 0, durationMilliseconds: 2000)
        let session = session()
        defer { session.invalidateAndCancel() }
        ASRStubProtocol.response.withLock { $0 = (429, Data()) }
        ASRStubProtocol.count.withLock { $0 = 0 }
        let provider = try AudioChatTranscriptionProvider(settings: settings, apiKey: { try await store.apiKey(for: settings) },
            padShortAudio: padShortAudio(), session: session, evidenceDirectory: root, wait: { _ in
                var edited = service
                edited.baseURL = URL(string: "https://changed.example/v1")!
                try await store.addOrUpdate(edited, apiKey: "new")
            })
        try await CloudRequestScope.$current.withValue(CloudRequestScope()) {
            do {
                _ = try await provider.transcribe(audio: audio)
                Issue.record("Expected changed endpoint")
            } catch let failure as TranscriptionFailure {
                guard case .changedEndpoint = failure.cause as? CloudTranscriptionError else { throw failure }
            }
        }
        #expect(ASRStubProtocol.count.withLock { $0 } == 1)
    }

    @Test func floatUploadIsPCM16WithUnchangedSourceAndSampleCount() throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("source.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let frames: AVAudioFrameCount = 120 * 16_000
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try #require(buffer.floatChannelData?[0])
        for i in 0..<Int(frames) { samples[i] = i.isMultiple(of: 2) ? 0.25 : -0.25 }
        try autoreleasepool {
            let writer = try AVAudioFile(forWriting: input, settings: format.settings)
            try writer.write(from: buffer)
        }
        let original = try Data(contentsOf: input)
        let audio = try TranscriptionAudio(localURL: input, sourceStartMilliseconds: 30000, durationMilliseconds: 120000)
        let encoder: @Sendable (TranscriptionAudio) throws -> CloudEncodedAudio = {
            CloudEncodedAudio(data: try TranscriptionAudioUpload.pcm16($0), filename: "audio.wav", contentType: "audio/wav")
        }
        let provider = try OpenAITranscriptionProvider(settings: settings(), apiKey: { "" },
            encodeAudio: encoder, evidenceDirectory: root)
        let body = root.appendingPathComponent("body.multipart")
        try provider.writeMultipart(encoded: encoder(audio), to: body, boundary: "vox")
        let data = try Data(contentsOf: body)
        let start = try #require(data.range(of: Data("RIFF".utf8))).lowerBound
        let end = try #require(data.range(of: Data("\r\n--vox--".utf8))).lowerBound
        #expect(end - start == 44 + 2 * Int(frames))
        #expect(data[start+34] == 16)
        #expect(Array(data[(start+44)..<(start+48)]) == [0, 32, 0, 224])
        #expect(try Data(contentsOf: input) == original)
        #expect(end - start < original.count / 2)
    }

    @Test func multipartUsesProtocolFieldsAndCancelsActiveHTTP() async throws {
        let modelID = "whisper-large-v3-turbo"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data([0x52, 0x49, 0x46, 0x46, 0, 255, 42])
        let input = root.appendingPathComponent("private-source.wav")
        let body = root.appendingPathComponent("body.multipart")
        try bytes.write(to: input)
        let audio = try TranscriptionAudio(localURL: input, sourceStartMilliseconds: 0, durationMilliseconds: 1000)
        let session = session()
        defer { session.invalidateAndCancel() }
        let provider = try OpenAITranscriptionProvider(settings: settings(modelID: modelID), apiKey: { "test-only-key" }, encodeAudio: rawEncoder(), session: session, evidenceDirectory: root)
        try provider.writeMultipart(encoded: rawEncoder()(audio), to: body, boundary: "test-boundary")
        let payload = try Data(contentsOf: body)
        let text = String(decoding: payload, as: UTF8.self)
        for value in ["name=\"model\"\r\n\r\n\(modelID)", "name=\"response_format\"\r\n\r\nverbose_json",
                      "name=\"timestamp_granularities[]\"\r\n\r\nsegment",
                      "name=\"timestamp_granularities[]\"\r\n\r\nword",
                      "name=\"temperature\"\r\n\r\n0", "name=\"language\"\r\n\r\nen"] {
            #expect(text.contains(value))
        }
        #expect(payload.range(of: bytes) != nil)
        #expect(!text.contains("private-source"))
        #expect(!text.contains("test-only-key"))
        #expect(text.hasSuffix("\r\n--test-boundary--\r\n"))
        ASRStubProtocol.hanging.withLock { $0 = true }
        ASRStubProtocol.count.withLock { $0 = 0 }
        ASRStubProtocol.stopped.withLock { $0 = false }
        defer { ASRStubProtocol.hanging.withLock { $0 = false } }
        let work = Task { try await provider.transcribe(audio: audio) }
        for _ in 0..<100 {
            if ASRStubProtocol.count.withLock({ $0 }) > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(ASRStubProtocol.count.withLock { $0 } == 1)
        work.cancel()
        do { _ = try await work.value; Issue.record("Cancelled request succeeded") }
        catch let error as TranscriptionFailure {
            #expect(error.isCancelled)
            #expect(error.evidenceURL != nil)
        }
        // URLSession may deliver stopLoading after its cancelled async call returns.
        // Observe the transport callback before this test releases its session and shared stub state.
        for _ in 0..<100 {
            if ASRStubProtocol.stopped.withLock({ $0 }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(ASRStubProtocol.stopped.withLock { $0 })
    }

    @Test func geminiContractPreservesRecognitionWhenOptionalModelAlignmentIsUnusable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("speech.wav")
        try Data("RIFF".utf8).write(to: url)
        let audio = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 5000, durationMilliseconds: 2000)
        let settings = try CloudTranscriptionServiceConfig(name: "Gemini", baseURL: URL(string: "https://asr.example/openai")!,
            modelID: "gemini-test", protocolKind: .geminiAudioChat).settings(languageCode: "en")
        let session = session()
        defer { session.invalidateAndCancel() }
        let provider = try AudioChatTranscriptionProvider(settings: settings, apiKey: { "test-key" }, padShortAudio: padShortAudio(), session: session, evidenceDirectory: root)
        let request = try #require(JSONSerialization.jsonObject(with: provider.requestBody(audioData: Data("RIFF".utf8), duration: 2)) as? [String: Any])
        let messages = try #require(request["messages"] as? [[String: Any]])
        let parts = try #require(messages.first?["content"] as? [[String: Any]])
        let input = try #require(parts.last?["input_audio"] as? [String: String])
        #expect(input == ["data": "UklGRg==", "format": "wav"])
        #expect((request["response_format"] as? [String: Any])?["type"] as? String == "json_schema")
        #expect(request["asr_options"] == nil)
        func response(_ text: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": "stop", "message": ["content": text]]]])
        }
        ASRStubProtocol.response.withLock { $0 = (200, try! response(#"{"text":"Hello.","segments":[{"start":0.2,"end":1.5,"text":"Hello."}]}"#)) }
        let evidence = try await provider.transcribe(audio: audio)
        #expect(evidence.segments.first?.timingSource == .modelGenerated)
        let cues = try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: 7000).cues
        #expect(cues.first?.startMilliseconds == 5200)
        #expect(ASRStubProtocol.lastRequest.withLock { $0?.url?.path } == "/openai/chat/completions")
        ASRStubProtocol.response.withLock { $0 = (200, try! response(#"{"text":"Hello.","segments":[{"start":1.8,"end":9.5,"text":"Hello."}]}"#)) }
        let padded = try await provider.transcribe(audio: audio)
        #expect(padded.cloudResult?.segments?.first?.end == 9.5)
        #expect(try SubtitleSegmenter.segment(padded, sourceID: UUID(), mediaDurationMilliseconds: 7000)
            .cues.first?.endMilliseconds == 7000)
        ASRStubProtocol.response.withLock { $0 = (200, try! response(#"{"text":"Hello.","segments":[{"start":2.8,"end":9.5,"text":"Hello."}]}"#)) }
        let coarse = try await provider.transcribe(audio: audio)
        #expect(coarse.cloudResult?.segments?.first?.end == 9.5)
        #expect(coarse.segments.first?.timingSource == .audioRange)
        let coarseCues = try SubtitleSegmenter.segment(coarse, sourceID: UUID(), mediaDurationMilliseconds: 7000).cues
        #expect(coarseCues.first?.startMilliseconds == 5000)
        #expect(coarseCues.first?.endMilliseconds == 7000)
        for (transcript, annotation) in [("Hello, world!", "Hello world"), ("版本1.5", "版本15"),
                                          ("Temperature -3", "Temperature 3"), ("Don't go.", "Dont go.")] {
            let payload = try JSONSerialization.data(withJSONObject: ["text": transcript,
                "segments": [["start": 0.2, "end": 1.5, "text": annotation]]])
            let body = try response(String(decoding: payload, as: UTF8.self))
            ASRStubProtocol.response.withLock { $0 = (200, body) }
            let preserved = try await provider.transcribe(audio: audio)
            #expect(preserved.segments.first?.timingSource == .audioRange)
            #expect(preserved.cloudResult?.segments?.first?.text == annotation)
            let cues = try SubtitleSegmenter.segment(preserved, sourceID: UUID(), mediaDurationMilliseconds: 7000).cues
            #expect(cues.map(\.sourceText) == [transcript])
        }
        ASRStubProtocol.response.withLock { $0 = (200, try! response(#"{"text":"Keep every word.","segments":[{"start":0.2,"end":1.5,"text":"Keep word."}]}"#)) }
        let mismatch = try await provider.transcribe(audio: audio)
        #expect(mismatch.segments.first?.text == "Keep every word.")
        #expect(mismatch.segments.first?.timingSource == .audioRange)
        #expect(mismatch.cloudResult?.segments?.first?.text == "Keep word.")
        ASRStubProtocol.response.withLock { $0 = (200, try! response(#"{"text":"Hello.","segments":[{"start":0.2,"end":1.5}]}"#)) }
        let missingAnnotation = try await provider.transcribe(audio: audio)
        #expect(missingAnnotation.segments.first?.text == "Hello.")
        #expect(missingAnnotation.segments.first?.timingSource == .audioRange)
        // A valid-looking payload is still incomplete when the service reports truncation.
        let truncated = try JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": "length",
            "message": ["content": #"{"text":"Hello.","segments":[]}"#]]]])
        ASRStubProtocol.response.withLock { $0 = (200, truncated) }
        do { _ = try await provider.transcribe(audio: audio); Issue.record("Truncated recognition accepted") }
        catch let error as TranscriptionFailure {
            #expect(error.evidence.outcome == .failed)
            #expect(error.evidence.cloudResult == nil)
        }
        #expect(try FileManager.default.subpathsOfDirectory(atPath: root.path).contains { $0.hasSuffix(".response.json") })
    }

    @Test func qwenDashScopeNativeProtocolFiniteBackoffSilenceAndTruncation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("speech.wav")
        try Data("RIFF".utf8).write(to: url)
        let audio = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 3000, durationMilliseconds: 2000)
        let settings = try CloudTranscriptionServiceConfig(name: "Qwen", baseURL: URL(string: "https://dashscope.example/api/v1")!,
            modelID: "qwen3-asr-flash", protocolKind: .qwenDashScope).settings(languageCode: "en", prompt: "Voxline")
        let session = session()
        defer { session.invalidateAndCancel() }
        let delays = Mutex<[TimeInterval]>([])
        let provider = try AudioChatTranscriptionProvider(settings: settings, apiKey: { "" }, padShortAudio: padShortAudio(), session: session,
            evidenceDirectory: root, wait: { delay in delays.withLock { $0.append(delay) } })
        let request = try #require(JSONSerialization.jsonObject(with: provider.requestBody(audioData: Data("RIFF".utf8), duration: 2)) as? [String: Any])
        let input = try #require(request["input"] as? [String: Any])
        let messages = try #require(input["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        #expect(messages[0]["role"] as? String == "system")
        #expect((messages[0]["content"] as? [[String: String]])?.first?["text"] == "Voxline")
        #expect((messages[1]["content"] as? [[String: String]])?.first?["audio"] == "data:audio/wav;base64,UklGRg==")
        let parameters = try #require(request["parameters"] as? [String: Any])
        let asrOptions = try #require(parameters["asr_options"] as? [String: Any])
        #expect(asrOptions["language"] as? String == "en")
        #expect(asrOptions["enable_itn"] as? Bool == true)
        #expect(asrOptions["enable_words"] as? Bool == true)
        ASRStubProtocol.response.withLock { $0 = (200, Data(#"{"output":{"choices":[{"finish_reason":"stop","message":{"content":[{"text":"你好。"}]}}]}}"#.utf8)) }
        ASRStubProtocol.statuses.withLock { $0 = [429, 503] }
        defer { ASRStubProtocol.statuses.withLock { $0 = [] } }
        let evidence = try await provider.transcribe(audio: audio)
        #expect(ASRStubProtocol.lastRequest.withLock { $0?.url?.path } == "/api/v1/services/aigc/multimodal-generation/generation")
        #expect(delays.withLock { $0 } == [0, 0])
        #expect(evidence.segments.first?.startSeconds == 3)
        #expect(evidence.segments.first?.endSeconds == 5)
        #expect(evidence.segments.first?.timingSource == .audioRange)
        ASRStubProtocol.response.withLock { $0.0 = 503 }
        ASRStubProtocol.count.withLock { $0 = 0 }
        do { _ = try await provider.transcribe(audio: audio); Issue.record("Retry limit missing") }
        catch let error as TranscriptionFailure { #expect(error.localizedDescription.contains("503")) }
        #expect(ASRStubProtocol.count.withLock { $0 } == 4)
        ASRStubProtocol.response.withLock { $0 = (200, Data(#"{"output":{"choices":[{"finish_reason":"length","message":{"content":[{"text":"Partial text"}]}}]}}"#.utf8)) }
        do { _ = try await provider.transcribe(audio: audio); Issue.record("Truncated response accepted") }
        catch let error as TranscriptionFailure {
            guard case .incompleteResponse("length") = error.cause as? CloudTranscriptionError else { throw error }
        }
        ASRStubProtocol.count.withLock { $0 = 0 }
        let silent = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 0, durationMilliseconds: 10_000, isSilent: true)
        #expect(try await provider.transcribe(audio: silent).segments.isEmpty)
        #expect(ASRStubProtocol.count.withLock { $0 } == 0)
        let long = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 0, durationMilliseconds: 20_001)
        await #expect(throws: TranscriptionFailure.self) { try await provider.transcribe(audio: long) }
    }

    @Test func qwenShortPCMUploadsSilenceWithoutChangingRecognitionRange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("tail.wav")
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320))
        buffer.frameLength = 320
        let samples = try #require(buffer.int16ChannelData?[0])
        for index in 0..<320 { samples[index] = Int16(index - 160) }
        do { let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true); try file.write(from: buffer) }
        let original = try Data(contentsOf: url)
        let audio = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 4_130_000, durationMilliseconds: 20)
        let settings = try CloudTranscriptionServiceConfig(name: "Qwen", baseURL: URL(string: "https://dashscope.example/api/v1")!,
            modelID: "qwen3-asr-flash", protocolKind: .qwenDashScope).settings()
        let session = session()
        defer { session.invalidateAndCancel() }
        let provider = try AudioChatTranscriptionProvider(settings: settings, apiKey: { "" }, padShortAudio: padShortAudio(), session: session, evidenceDirectory: root)
        let padded = try TranscriptionAudioUpload.pcm16(audio, minimumDurationMilliseconds: 1_000)
        let paddedURL = root.appendingPathComponent("padded.wav")
        try padded.write(to: paddedURL)
        let decoded = try AVAudioFile(forReading: paddedURL, commonFormat: .pcmFormatInt16, interleaved: true)
        let decodedBuffer = try #require(AVAudioPCMBuffer(pcmFormat: decoded.processingFormat, frameCapacity: 16_000))
        try decoded.read(into: decodedBuffer)
        let decodedSamples = try #require(decodedBuffer.int16ChannelData?[0])
        #expect(decoded.length == 16_000 && decodedBuffer.frameLength == 16_000)
        #expect((0..<320).allSatisfy { decodedSamples[$0] == samples[$0] })
        #expect((320..<16_000).allSatisfy { decodedSamples[$0] == 0 })
        ASRStubProtocol.response.withLock { $0 = (200, Data(#"{"output":{"choices":[{"finish_reason":"stop","message":{"content":[{"text":"Tail"}]}}]}}"#.utf8)) }
        let evidence = try await provider.transcribe(audio: audio)
        #expect(evidence.durationMilliseconds == 20 && evidence.sourceStartMilliseconds == 4_130_000)
        #expect(evidence.segments.first?.endSeconds == 4130.02)
        #expect(evidence.segments.first?.timingSource == .audioRange)
        #expect(try Data(contentsOf: url) == original)
        let inconsistent = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 0, durationMilliseconds: 80)
        await #expect(throws: TranscriptionFailure.self) { try await provider.transcribe(audio: inconsistent) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXLINE_QWEN_RETRY_FIXTURE"] != nil))
    func realQwenShortRetryKeepsCompletedTaskResults() async throws {
        struct Fixture: Decodable {
            let taskPath: String
            let audioPaths: [String]
        }
        let environment = ProcessInfo.processInfo.environment
        let fixturePath = try #require(environment["VOXLINE_QWEN_RETRY_FIXTURE"])
        let key = try #require(environment["VOXLINE_QWEN_API_KEY"])
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: fixturePath)))
        let original = try TaskDocumentCodec.decode(Data(contentsOf: URL(fileURLWithPath: fixture.taskPath)))
        var task = original
        let originalItem = try #require(original.items.first)
        let checkpoint = try #require(originalItem.checkpoint)
        let pending = checkpoint.chunks.filter { !$0.isCompleted }
        #expect(pending.count == fixture.audioPaths.count)
        let root = URL(fileURLWithPath: fixturePath).deletingLastPathComponent().appendingPathComponent("qwen-retry-evidence")
        let provider = try AudioChatTranscriptionProvider(settings: task.parameters.transcription, apiKey: { key }, padShortAudio: padShortAudio(), evidenceDirectory: root)
        for (chunk, path) in zip(pending, fixture.audioPaths) {
            let audio = try TranscriptionAudio(localURL: URL(fileURLWithPath: path),
                sourceStartMilliseconds: chunk.range.sourceStartMilliseconds, durationMilliseconds: chunk.range.durationMilliseconds)
            let sourceID = try task.items[0].beginTranscriptionChunk(chunk.id)
            let evidence = try await provider.transcribe(audio: audio)
            let result = try SubtitleSegmenter.segment(evidence, sourceID: sourceID,
                mediaDurationMilliseconds: checkpoint.media.durationMilliseconds)
            try task.items[0].commitTranscriptionChunk(chunk.id, result: result)
        }
        #expect(task.items[0].checkpoint?.chunks.allSatisfy(\.isCompleted) == true)
        for chunk in checkpoint.chunks where chunk.isCompleted {
            #expect(task.items[0].checkpoint?.chunks.first(where: { $0.id == chunk.id }) == chunk)
        }
        for cue in originalItem.cues { #expect(task.items[0].cues.first(where: { $0.id == cue.id }) == cue) }
        #expect(task.parameters == original.parameters)
        #expect(try TaskDocumentCodec.decode(TaskDocumentCodec.encode(task)) == task)
    }

    @Test @MainActor func missingOrInvalidProtocolFailsLoadingAndPreservesConfiguration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("services.json")
        let vault = TestCredentialVault()
        let store = CloudTranscriptionServiceStore(storageURL: url, vault: vault, autoLoad: false)
        let service = CloudTranscriptionServiceConfig(name: "ASR", baseURL: URL(string: "https://asr.example/v1")!)
        try await store.addOrUpdate(service, apiKey: "test-only-key")
        let frozen = try service.settings()
        let valid = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(service)) as? [String: Any])
        let invalidProtocols: [Any?] = [nil, NSNull(), "unsupported-protocol", 7]
        for value in invalidProtocols {
            var object = valid
            object["protocolKind"] = value
            let broken = try JSONSerialization.data(withJSONObject: [object])
            try broken.write(to: url)
            await store.load()
            #expect(store.errorMessage != nil)
            #expect(store.services == [service])
            #expect(try Data(contentsOf: url) == broken)
            #expect(await vault.read(serviceID: service.id) == "test-only-key")
            await #expect(throws: TranslationServiceError.configurationUnavailable) { try await store.apiKey(for: frozen) }
            let reopened = CloudTranscriptionServiceStore(storageURL: url, vault: vault, autoLoad: false)
            await reopened.load()
            #expect(reopened.errorMessage != nil)
            #expect(reopened.services.isEmpty)
        }
    }

    @Test @MainActor func metadataHasNoKeyAndEndpointChangesRequireExplicitRebinding() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("services.json")
        let vault = TestCredentialVault()
        let store = CloudTranscriptionServiceStore(storageURL: url, vault: vault, autoLoad: false)
        var service = CloudTranscriptionServiceConfig(name: "Groq", baseURL: URL(string: "https://api.groq.com/openai/v1")!, modelID: "whisper-large-v3-turbo")
        try await store.addOrUpdate(service, apiKey: "test-only-key")
        let frozen = try service.settings()
        #expect(try await store.apiKey(for: frozen) == "test-only-key")
        #expect(!String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("test-only-key"))
        let reopened = CloudTranscriptionServiceStore(storageURL: url, vault: vault, autoLoad: false)
        await reopened.load()
        #expect(reopened.errorMessage == nil)
        #expect(reopened.services == [service])
        service.modelID = "custom-asr-model"
        try await store.addOrUpdate(service, apiKey: "test-only-key")
        #expect(frozen.modelID == "whisper-large-v3-turbo")
        #expect(try await store.apiKey(for: frozen) == "test-only-key")
        service.baseURL = URL(string: "https://other.example/v1")!
        try await store.addOrUpdate(service, apiKey: "new-key")
        await #expect(throws: CloudTranscriptionError.changedEndpoint) { try await store.apiKey(for: frozen) }
        let task = ProcessingTask(parameters: .init(transcription: frozen, translation: nil))
        #expect(try TaskDocumentCodec.decode(TaskDocumentCodec.encode(task)).parameters.transcription == frozen)
    }

    @Test func openAIWordAlignmentPreservesPunctuationPromptAndDiarizeSpeaker() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("speech.wav")
        try Data("RIFF".utf8).write(to: url)
        let audio = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 10_000, durationMilliseconds: 4_000)
        let session = session()
        defer { session.invalidateAndCancel() }

        // 1) verbose_json with top-level words[] stripped of punctuation re-attaches punctuation losslessly.
        let verboseSettings = try CloudTranscriptionServiceConfig(name: "OpenAI", baseURL: URL(string: "https://asr.example/v1")!,
            modelID: "whisper-1", protocolKind: .audioTranscriptions).settings(languageCode: "en", prompt: "Voxline, Swift")
        let verboseProvider = try OpenAITranscriptionProvider(settings: verboseSettings, apiKey: { "k" },
            encodeAudio: rawEncoder(), session: session, evidenceDirectory: root)
        let multipartURL = root.appendingPathComponent("prompt.multipart")
        try verboseProvider.writeMultipart(encoded: rawEncoder()(audio), to: multipartURL, boundary: "b")
        let multipartText = String(decoding: try Data(contentsOf: multipartURL), as: UTF8.self)
        #expect(multipartText.contains("name=\"prompt\"\r\n\r\nVoxline, Swift"))

        let verboseResponse = #"{"text":"Hello, world! Welcome.","language":"en","segments":[{"start":0.1,"end":3.2,"text":"Hello, world! Welcome."}],"words":[{"word":"Hello","start":0.1,"end":0.5},{"word":"world","start":0.6,"end":1.1},{"word":"Welcome","start":2.2,"end":3.2}]}"#
        ASRStubProtocol.response.withLock { $0 = (200, Data(verboseResponse.utf8)) }
        let verboseEvidence = try await verboseProvider.transcribe(audio: audio)
        #expect(verboseEvidence.detectedLanguage == "en")
        let words = try #require(verboseEvidence.segments.first?.words)
        #expect(words.map(\.text) == ["Hello,", " world!", " Welcome."])
        #expect(words.map(\.startSeconds) == [10.1, 10.6, 12.2])
        let segmented = try SubtitleSegmenter.segment(verboseEvidence, sourceID: UUID(), mediaDurationMilliseconds: 14_000)
        #expect(segmented.entries.allSatisfy { $0.alignment == .words })
        #expect(segmented.cues.map(\.sourceText).joined(separator: " ") == "Hello, world! Welcome.")

        // 2) openAIDiarize sends diarized_json and propagates speaker into SubtitleCue.
        let diarizeSettings = try CloudTranscriptionServiceConfig(name: "Diarize", baseURL: URL(string: "https://asr.example/v1")!,
            modelID: "gpt-4o-transcribe-diarize", protocolKind: .openAIDiarize).settings(languageCode: "en")
        let diarizeProvider = try OpenAITranscriptionProvider(settings: diarizeSettings, apiKey: { "k" },
            encodeAudio: rawEncoder(), session: session, evidenceDirectory: root)
        let diarizeBody = root.appendingPathComponent("diarize.multipart")
        try diarizeProvider.writeMultipart(encoded: rawEncoder()(audio), to: diarizeBody, boundary: "d")
        let diarizeText = String(decoding: try Data(contentsOf: diarizeBody), as: UTF8.self)
        #expect(diarizeText.contains("name=\"response_format\"\r\n\r\ndiarized_json"))
        #expect(!diarizeText.contains("timestamp_granularities"))
        let diarizeResponse = #"{"text":"Hi there. Hello!","segments":[{"start":0.2,"end":1.2,"text":"Hi there.","speaker":"Speaker A"},{"start":1.5,"end":2.8,"text":"Hello!","speaker":"Speaker B"}]}"#
        ASRStubProtocol.response.withLock { $0 = (200, Data(diarizeResponse.utf8)) }
        let diarizeEvidence = try await diarizeProvider.transcribe(audio: audio)
        let diarizeCues = try SubtitleSegmenter.segment(diarizeEvidence, sourceID: UUID(), mediaDurationMilliseconds: 14_000).cues
        #expect(diarizeCues.map(\.speaker) == ["Speaker A", "Speaker B"])
    }

    @Test func deepgramContractBuildsQueryTokenAuthAndParsesUtterancesAndFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("speech.flac")
        try Data("fLaC".utf8).write(to: url)
        let audio = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 5_000, durationMilliseconds: 4_000)
        let session = session()
        defer { session.invalidateAndCancel() }

        let settings = try CloudTranscriptionServiceConfig(name: "Deepgram", baseURL: URL(string: "https://api.deepgram.com/v1")!,
            modelID: "nova-3", protocolKind: .deepgram).settings(languageCode: nil, prompt: "Voxline, WhisperKit\nSwift")
        let flacStub: @Sendable (TranscriptionAudio) throws -> CloudEncodedAudio = {
            CloudEncodedAudio(data: try Data(contentsOf: $0.localURL), filename: "audio.flac", contentType: "audio/flac")
        }
        let provider = try DeepgramTranscriptionProvider(settings: settings, apiKey: { "dg-secret" },
            encodeAudio: flacStub, session: session, evidenceDirectory: root, wait: { _ in })

        let utteranceResponse = """
        {"results":{"channels":[{"detected_language":"en","alternatives":[{"transcript":"Hello, Voxline. Welcome."}]}],
        "utterances":[
          {"start":0.2,"end":1.4,"transcript":"Hello, Voxline.","speaker":0,"words":[
            {"word":"hello","punctuated_word":"Hello,","start":0.2,"end":0.7,"confidence":0.99,"speaker":0},
            {"word":"voxline","punctuated_word":"Voxline.","start":0.8,"end":1.4,"confidence":0.98,"speaker":0}
          ]},
          {"start":2.0,"end":3.1,"transcript":"Welcome.","speaker":1,"words":[
            {"word":"welcome","punctuated_word":"Welcome.","start":2.0,"end":3.1,"confidence":0.97,"speaker":1}
          ]}
        ]}}
        """
        ASRStubProtocol.response.withLock { $0 = (200, Data(utteranceResponse.utf8)) }
        let evidence = try await provider.transcribe(audio: audio)
        let request = try #require(ASRStubProtocol.lastRequest.withLock { $0 })
        #expect(request.url?.path == "/v1/listen")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Token dg-secret")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "audio/flac")
        let requestURL = try #require(request.url)
        let queryItems = try #require(URLComponents(url: requestURL, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(queryItems.contains(.init(name: "model", value: "nova-3")))
        #expect(queryItems.contains(.init(name: "diarize", value: "true")))
        #expect(queryItems.contains(.init(name: "utterances", value: "true")))
        #expect(queryItems.contains(.init(name: "detect_language", value: "true")))
        #expect(queryItems.filter { $0.name == "keyterm" }.map(\.value) == ["Voxline", "WhisperKit", "Swift"])

        #expect(evidence.detectedLanguage == "en")
        let cues = try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: 9_000).cues
        #expect(cues.map(\.speaker) == ["Speaker 1", "Speaker 2"])
        #expect(cues.first?.startMilliseconds == 5_200)

        // Fallback when utterances is absent: parses channels[0].alternatives[0].
        let fallbackResponse = """
        {"results":{"channels":[{"detected_language":"ja","alternatives":[{"transcript":"こんにちは","words":[
          {"word":"こんにちは","start":0.3,"end":1.2,"confidence":0.95,"speaker":2}
        ]}]}]}}
        """
        ASRStubProtocol.response.withLock { $0 = (200, Data(fallbackResponse.utf8)) }
        let fallbackEvidence = try await provider.transcribe(audio: audio)
        #expect(fallbackEvidence.detectedLanguage == "ja")
        #expect(fallbackEvidence.segments.first?.speaker == "Speaker 3")
    }

    @Test func elevenLabsContractUsesXiAPIKeySanitizesKeytermsAndGroupsSpeakers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("speech.flac")
        try Data("fLaC".utf8).write(to: url)
        let audio = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 2_000, durationMilliseconds: 5_000)
        let session = session()
        defer { session.invalidateAndCancel() }

        let settings = try CloudTranscriptionServiceConfig(name: "ElevenLabs", baseURL: URL(string: "https://api.elevenlabs.io/v1")!,
            modelID: "scribe_v2", protocolKind: .elevenLabs).settings(languageCode: "en", prompt: "Voxline, <bad>{term}")
        let flacStub: @Sendable (TranscriptionAudio) throws -> CloudEncodedAudio = {
            CloudEncodedAudio(data: try Data(contentsOf: $0.localURL), filename: "audio.flac", contentType: "audio/flac")
        }
        let provider = try ElevenLabsTranscriptionProvider(settings: settings, apiKey: { "xi-secret" },
            encodeAudio: flacStub, session: session, evidenceDirectory: root, wait: { _ in })

        let bodyURL = root.appendingPathComponent("xi.multipart")
        try provider.writeMultipart(encoded: flacStub(audio), to: bodyURL, boundary: "xi")
        let multipart = String(decoding: try Data(contentsOf: bodyURL), as: UTF8.self)
        #expect(multipart.contains("name=\"model_id\"\r\n\r\nscribe_v2"))
        #expect(multipart.contains("name=\"diarize\"\r\n\r\ntrue"))
        #expect(multipart.contains("name=\"timestamps_granularity\"\r\n\r\nword"))
        #expect(multipart.contains("name=\"language_code\"\r\n\r\nen"))
        #expect(multipart.contains("name=\"keyterms\"\r\n\r\nVoxline"))
        #expect(multipart.contains("name=\"keyterms\"\r\n\r\nbadterm"))

        let responseJSON = """
        {"language_code":"en","text":"Hello world. Next turn.","words":[
          {"text":"Hello","start":0.1,"end":0.5,"type":"word","speaker_id":"speaker_0"},
          {"text":" ","start":0.5,"end":0.6,"type":"spacing","speaker_id":"speaker_0"},
          {"text":"world.","start":0.6,"end":1.1,"type":"word","speaker_id":"speaker_0"},
          {"text":"(laughter)","start":1.2,"end":1.5,"type":"audio_event","speaker_id":"speaker_0"},
          {"text":"Next","start":1.8,"end":2.2,"type":"word","speaker_id":"speaker_1"},
          {"text":" ","start":2.2,"end":2.3,"type":"spacing","speaker_id":"speaker_1"},
          {"text":"turn.","start":2.3,"end":2.9,"type":"word","speaker_id":"speaker_1"}
        ]}
        """
        ASRStubProtocol.response.withLock { $0 = (200, Data(responseJSON.utf8)) }
        let evidence = try await provider.transcribe(audio: audio)
        let request = try #require(ASRStubProtocol.lastRequest.withLock { $0 })
        #expect(request.url?.path == "/v1/speech-to-text")
        #expect(request.value(forHTTPHeaderField: "xi-api-key") == "xi-secret")
        #expect(evidence.detectedLanguage == "en")
        let cues = try SubtitleSegmenter.segment(evidence, sourceID: UUID(), mediaDurationMilliseconds: 7_000).cues
        #expect(cues.map(\.sourceText) == ["Hello world.", "Next turn."])
        #expect(cues.map(\.speaker) == ["Speaker 1", "Speaker 2"])
    }

    @Test func geminiContextAndDashScopeWordTimestampsWorkEndToEnd() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("speech.wav")
        try Data("RIFF".utf8).write(to: url)
        let audio = try TranscriptionAudio(localURL: url, sourceStartMilliseconds: 10_000, durationMilliseconds: 4_000)
        let session = session()
        defer { session.invalidateAndCancel() }

        // Gemini prompt + read-only previousText continuity hint.
        let geminiSettings = try CloudTranscriptionServiceConfig(name: "Gemini", baseURL: URL(string: "https://asr.example/v1")!,
            modelID: "gemini-2.5-flash", protocolKind: .geminiAudioChat).settings(languageCode: "en", prompt: "Voxline")
        let geminiProvider = try AudioChatTranscriptionProvider(settings: geminiSettings, apiKey: { "k" },
            padShortAudio: padShortAudio(), session: session, evidenceDirectory: root)
        let body = try #require(JSONSerialization.jsonObject(with: geminiProvider.requestBody(
            audioData: Data("RIFF".utf8), duration: 4,
            context: .init(previousText: "Previous sentence."))) as? [String: Any])
        let messages = try #require(body["messages"] as? [[String: Any]])
        let contentParts = try #require(messages.first?["content"] as? [[String: Any]])
        let textPrompt = try #require(contentParts.first?["text"] as? String)
        #expect(textPrompt.contains("Vocabulary and style hint: Voxline"))
        #expect(textPrompt.contains("Previous context (read-only continuity hint; never repeat it): Previous sentence."))

        // DashScope native sentences + millisecond words + annotations language.
        let dashSettings = try CloudTranscriptionServiceConfig(name: "Qwen", baseURL: URL(string: "https://dashscope.example/api/v1")!,
            modelID: "qwen3-asr-flash", protocolKind: .qwenDashScope).settings()
        let dashProvider = try AudioChatTranscriptionProvider(settings: dashSettings, apiKey: { "k" },
            padShortAudio: padShortAudio(), session: session, evidenceDirectory: root)
        let dashResponse = """
        {"output":{
          "choices":[{"finish_reason":"stop","message":{"content":[{"text":"你好，世界。"}],"annotations":[{"language":"zh"}]}}],
          "sentences":[{"begin_time":200,"end_time":1800,"text":"你好，世界。","words":[
            {"begin_time":200,"end_time":900,"text":"你好","punctuation":"，"},
            {"begin_time":900,"end_time":1800,"text":"世界","punctuation":"。"}
          ]}]
        }}
        """
        ASRStubProtocol.response.withLock { $0 = (200, Data(dashResponse.utf8)) }
        let dashEvidence = try await dashProvider.transcribe(audio: audio)
        #expect(dashEvidence.detectedLanguage == "zh")
        #expect(dashEvidence.segments.first?.timingSource == .service)
        #expect(dashEvidence.segments.first?.words?.map(\.text) == ["你好，", "世界。"])
        let cues = try SubtitleSegmenter.segment(dashEvidence, sourceID: UUID(), mediaDurationMilliseconds: 14_000).cues
        #expect(cues.first?.startMilliseconds == 10_200)
        #expect(cues.first?.endMilliseconds == 11_800)
        #expect(cues.first?.sourceText == "你好，世界。")
    }
}

private final class ASRStubProtocol: URLProtocol, @unchecked Sendable {
    static let response = Mutex((200, Data()))
    static let statuses = Mutex<[Int]>([])
    static let lastRequest = Mutex<URLRequest?>(nil)
    static let count = Mutex(0)
    static let hanging = Mutex(false)
    static let stopped = Mutex(false)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lastRequest.withLock { $0 = request }
        Self.count.withLock { $0 += 1 }
        if Self.hanging.withLock({ $0 }) { return }
        let (defaultStatus, data) = Self.response.withLock { $0 }
        let status = Self.statuses.withLock { $0.isEmpty ? defaultStatus : $0.removeFirst() }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["x-request-id":"test-request", "Retry-After":"0"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { Self.stopped.withLock { $0 = true } }
}
