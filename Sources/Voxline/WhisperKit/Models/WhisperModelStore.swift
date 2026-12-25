import Foundation
import AVFoundation
import VoxlineCore
internal import WhisperKit

public enum WhisperModelDownloadProgress: Sendable {
    case files(component: String, fraction: Double)
    case checking
}

public struct WhisperModelInventory: Sendable {
    public enum State: Sendable { case missing, installed, loaded, incomplete(reason: String) }
    public let directory: URL
    public let revision: String
    public let byteCount: Int64
    public let state: State
}

/// Owns local model installations and the single SDK worker used by transcription.
public actor WhisperModelStore {
    public static let shared = WhisperModelStore()
    private let directory: URL?
    private var loadedKit: WhisperKit?
    private var loadedModelID: String?
    private var memoryPressureMonitor: MemoryPressureMonitor?
    private var pendingMemoryPressureUnload = false
    private var operating = false {
        didSet {
            for observer in activityObservers.values { observer.yield(operating) }
            if !operating {
                if pendingMemoryPressureUnload { clearLoadedModel() }
                if loadedKit == nil { memoryPressureMonitor = nil }
            }
        }
    }
    private var activityObservers: [UUID: AsyncStream<Bool>.Continuation] = [:]

    public init(directory: URL? = nil) { self.directory = directory }

    public func activityChanges() -> AsyncStream<Bool> {
        let id = UUID()
        // Keep at most 2 transitions (initial state + latest toggle) so slow observers never miss idle/busy changes.
        let (stream, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(2))
        activityObservers[id] = continuation
        continuation.yield(operating)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeActivityObserver(id) }
        }
        return stream
    }

    private func removeActivityObserver(_ id: UUID) { activityObservers[id] = nil }

    public func inventory(modelID: String) throws -> WhisperModelInventory {
        let model = try WhisperModels.model(id: modelID)
        let root = try installationDirectory(modelID: modelID)
        if !FileManager.default.fileExists(atPath: root.path) {
            return WhisperModelInventory(directory: root, revision: WhisperModels.revision, byteCount: 0, state: .missing)
        }
        let bytes = try Self.diskUsage(in: root)
        do {
            let receipt = try JSONDecoder().decode(ModelInstallation.self,
                from: Data(contentsOf: root.appendingPathComponent("installation.json")))
            guard receipt.modelID == modelID else { throw WhisperModelError.unknownModel }
            let hub = HubApiWrapper(downloadBase: root)
            let modelDirectory = hub.localRepoLocation(.init(id: WhisperModels.repository)).appendingPathComponent(modelID)
            let tokenizer = hub.localRepoLocation(.init(id: model.tokenizerRepository))
            try ModelInstallation.verify(receipt.modelFiles, in: modelDirectory, required: ModelInstallation.modelPaths)
            try ModelInstallation.verify(receipt.tokenizerFiles, in: tokenizer, required: ModelInstallation.tokenizerPaths)
            return WhisperModelInventory(directory: root, revision: receipt.modelRevision, byteCount: bytes,
                                         state: loadedModelID == modelID ? .loaded : .installed)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return WhisperModelInventory(directory: root, revision: WhisperModels.revision, byteCount: bytes, state: .incomplete(reason: error.localizedDescription))
        }
    }

    /// Re-download is an explicit fresh installation; partial files remain visible after cancellation.
    public func download(modelID: String,
                         onProgress: @escaping @Sendable (WhisperModelDownloadProgress) -> Void) async throws {
        let model = try WhisperModels.model(id: modelID)
        guard !operating else { throw WhisperTranscriptionError.busy }
        try Task.checkCancellation()
        try unload(modelID: modelID)
        operating = true
        defer { operating = false }
        let root = try installationDirectory(modelID: modelID)
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let hub = HubApiWrapper(downloadBase: root)
        let modelRoot = try await hub.snapshot(from: .init(id: WhisperModels.repository),
            revision: WhisperModels.revision, matching: ["\(modelID)/*"]) { progress in
                onProgress(.files(component: String(localized: "权重", bundle: voxlineLocalizationBundle), fraction: progress.fractionCompleted))
            }
        // The pinned SDK may return partial files instead of throwing when cancelled.
        try Task.checkCancellation()
        let tokenizer = try await hub.snapshot(from: .init(id: model.tokenizerRepository),
            revision: model.tokenizerRevision, matching: ModelInstallation.tokenizerPaths) { progress in
                onProgress(.files(component: String(localized: "分词器", bundle: voxlineLocalizationBundle), fraction: progress.fractionCompleted))
            }
        try Task.checkCancellation()
        onProgress(.checking)
        let receipt = ModelInstallation(modelID: modelID, modelRepository: WhisperModels.repository,
            modelRevision: WhisperModels.revision,
            modelFiles: try ModelInstallation.files(in: modelRoot.appendingPathComponent(modelID), required: ModelInstallation.modelPaths),
            tokenizerRepository: model.tokenizerRepository, tokenizerRevision: model.tokenizerRevision,
            tokenizerFiles: try ModelInstallation.files(in: tokenizer, required: ModelInstallation.tokenizerPaths))
        try Task.checkCancellation()
        try JSONEncoder().encode(receipt).write(to: root.appendingPathComponent("installation.json"), options: .atomic)
    }

    public func load(modelID: String) async throws {
        try Task.checkCancellation()
        guard !operating else { throw WhisperTranscriptionError.busy }
        if loadedModelID == modelID { return }
        operating = true
        defer { operating = false }
        try await loadModel(modelID: modelID)
    }

    private func loadModel(modelID: String) async throws {
        let model = try WhisperModels.model(id: modelID)
        let inventory = try inventory(modelID: modelID)
        guard case .installed = inventory.state else {
            if case .incomplete(let reason) = inventory.state { throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: reason]) }
            throw WhisperModelError.notInstalled
        }
        let hub = HubApiWrapper(downloadBase: inventory.directory)
        let modelDirectory = hub.localRepoLocation(.init(id: WhisperModels.repository)).appendingPathComponent(modelID)
        let tokenizer = hub.localRepoLocation(.init(id: model.tokenizerRepository))
        // Release the previous worker before loading another model to avoid holding both sets of weights.
        loadedKit = nil
        loadedModelID = nil
        if memoryPressureMonitor == nil {
            memoryPressureMonitor = MemoryPressureMonitor { [weak self] in
                Task { await self?.unloadIfIdle() }
            }
        }
        let kit = try await Self.loadedModel(model: modelDirectory, tokenizer: tokenizer, modelID: modelID)
        try Task.checkCancellation()
        loadedKit = kit
        loadedModelID = modelID
    }

    private func clearLoadedModel() {
        loadedKit = nil
        loadedModelID = nil
        pendingMemoryPressureUnload = false
        memoryPressureMonitor = nil
    }

    public func unload(modelID: String) throws {
        guard !operating else { throw WhisperTranscriptionError.busy }
        if loadedModelID == modelID { clearLoadedModel() }
    }

    /// Releases a resident model immediately when idle, or defers release until the active operation ends.
    public func unloadIfIdle() {
        if operating {
            pendingMemoryPressureUnload = true
            return
        }
        clearLoadedModel()
    }

    public func delete(modelID: String) throws {
        _ = try WhisperModels.model(id: modelID)
        guard !operating else { throw WhisperTranscriptionError.busy }
        try unload(modelID: modelID)
        try FileManager.default.removeItem(at: installationDirectory(modelID: modelID))
    }

    func transcribe(audio: TranscriptionAudio, settings: TranscriptionSettings, seeker: TranscriptionEvidenceSeeker,
                    context: TranscriptionRunContext, onProgress: @escaping @Sendable (VoxlineCore.TranscriptionProgress) -> Void)
        async throws -> (segments: [RawTranscriptionSegment], detectedLanguage: String?) {
        guard !operating else { throw WhisperTranscriptionError.busy }
        operating = true
        defer { operating = false }
        try Task.checkCancellation()
        onProgress(.readingAudio)
        let audioArray = try Self.readPCMSamples(audio)
        if loadedModelID != settings.modelID {
            onProgress(.loadingModel)
            try await loadModel(modelID: settings.modelID)
        }
        try Task.checkCancellation()
        guard let kit = loadedKit, loadedModelID == settings.modelID else { throw WhisperModelError.notInstalled }
        let previousSeeker = kit.segmentSeeker
        kit.segmentSeeker = seeker
        defer { seeker.stopProgress(); kit.segmentSeeker = previousSeeker }
        var language = settings.languageCode
        if settings.languageMode == .automatic {
            if let locked = context.lockedLanguage, Constants.languageCodes.contains(locked) {
                language = locked
            } else {
                onProgress(.detectingLanguage)
                // The SDK transcription loop silently defaults after detection errors. This entry fails explicitly.
                let detected = try await kit.detectLangauge(audioArray: audioArray)
                guard Constants.languageCodes.contains(detected.language) else {
                    throw WhisperTranscriptionError.unsupportedLanguage(detected.language)
                }
                language = detected.language
            }
        }
        try Task.checkCancellation()
        // A retry resets the decoder at fresh boundaries while keeping one source timeline and checkpoint.
        // An odd timestamp count lets WhisperKit use the exact PCM frame count for the final endpoint.
        var clips: [Float] = []
        if context.splitWindows, audioArray.count >= 16_000 {
            clips = [0]
            let step = min(480_000, audioArray.count / 2)
            for frame in stride(from: step, through: audioArray.count - 8_000, by: step) {
                let boundary = Float(frame) / 16_000
                clips += [boundary, boundary]
            }
        }
        let promptTokens = Self.encodedPromptTokens(settings.prompt, tokenizer: kit.tokenizer)
        let options = DecodingOptions(language: language,
            detectLanguage: false, skipSpecialTokens: true, wordTimestamps: true,
            clipTimestamps: clips, windowClipTime: 0.02, promptTokens: promptTokens,
            suppressBlank: true, compressionRatioThreshold: 2.4, logProbThreshold: -1.0, noSpeechThreshold: 0.6,
            concurrentWorkerCount: 1, chunkingStrategy: ChunkingStrategy.none)
        // Array entry bypasses the SDK incremental/VAD loader and its partial-success result merger.
        // SDK progress is dispatched in detached tasks: cancellation must belong to the caller's operation.
        let results = try await withTaskCancellationHandler {
            try await kit.transcribe(audioArray: audioArray, decodeOptions: options) { progress in
                if seeker.recordProgress(text: progress.text, tokens: progress.tokens) {
                    onProgress(.decoding(tokenCount: progress.tokens.count))
                }
                return seeker.isCancelled ? false : nil
            }
        } onCancel: { seeker.cancel() }
        seeker.stopProgress()
        try Task.checkCancellation()
        let segments = results.flatMap { $0.segments.map { TranscriptionEvidenceSeeker.raw($0, offset: seeker.sourceOffsetSeconds) } }
        let validated = try TranscriptionEvidenceSeeker.validatedSegments(windows: seeker.windows,
            sourceOffsetSeconds: seeker.sourceOffsetSeconds, frameCount: audioArray.count, returnedSegments: segments)
        let detectedLanguage = seeker.windows
            .first(where: { !$0.skippedAsNoSpeech && !$0.segmentsBeforeAlignment.isEmpty })?.language
        return (validated, detectedLanguage)
    }

    /// Encodes an optional task prompt within Whisper's 200-token conditioning budget.
    static func encodedPromptTokens(_ prompt: String?, tokenizer: (any WhisperTokenizer)?) -> [Int]? {
        guard let prompt, let tokenizer else { return nil }
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let tokens = tokenizer.encode(text: " " + trimmed)
            .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        return tokens.isEmpty ? nil : Array(tokens.prefix(200))
    }

    /// AVAudioFile may return fewer frames than requested. Read until the declared PCM length is consumed.
    static func readPCMSamples(_ audio: TranscriptionAudio) throws -> [Float] {
        let file = try AVAudioFile(forReading: audio.localURL)
        let format = file.processingFormat
        // Enforce the 120s chunk limit (120 * 16_000 = 1_920_000 samples at 16 kHz mono Float32).
        guard format.sampleRate == 16_000, format.channelCount == 1,
              file.fileFormat.commonFormat == .pcmFormatFloat32, file.length > 0, file.length <= 1_920_000,
              audio.durationMilliseconds == (file.length + 15) / 16 else {
            throw WhisperTranscriptionError.invalidAudio
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000) else {
            throw WhisperTranscriptionError.invalidAudio
        }
        var samples = [Float]()
        samples.reserveCapacity(Int(file.length))
        while samples.count < Int(file.length) {
            try Task.checkCancellation()
            let requested = min(16_000, Int(file.length) - samples.count)
            try file.read(into: buffer, frameCount: AVAudioFrameCount(requested))
            guard buffer.frameLength > 0, Int(buffer.frameLength) <= requested, let data = buffer.floatChannelData?[0] else {
                throw WhisperTranscriptionError.invalidAudio
            }
            samples.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
        }
        return samples
    }

    private func installationDirectory(modelID: String) throws -> URL {
        let base: URL
        if let directory { base = directory }
        else {
            base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
                .appendingPathComponent("Voxline/Models", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent(modelID, isDirectory: true)
    }

    private static func diskUsage(in directory: URL) throws -> Int64 {
        var bytes: Int64 = 0
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey])
            if values.isDirectory == true { bytes += try diskUsage(in: url) }
            else if values.isRegularFile == true, let size = values.fileSize { bytes += Int64(size) }
        }
        return bytes
    }

    private nonisolated static func loadedModel(model: URL, tokenizer: URL, modelID: String) async throws -> sending WhisperKit {
        let config = try WhisperKitConfiguration.localModel(at: model,
            settings: TranscriptionSettings(modelID: modelID))
        config.load = false
        config.tokenizerFolder = tokenizer
        // Parse the pinned local tokenizer before SDK loading; malformed JSON must fail here.
        _ = try await AutoTokenizerWrapper.from(modelFolder: tokenizer)
        let kit = try await WhisperKit(config)
        try Task.checkCancellation()
        try await kit.loadModels()
        guard kit.modelState == .loaded else { throw WhisperModelError.notInstalled }
        return kit
    }
}

private final class MemoryPressureMonitor: @unchecked Sendable {
    private let source: any DispatchSourceMemoryPressure

    init(onPressure: @escaping @Sendable () -> Void) {
        source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler(handler: onPressure)
        source.resume()
    }

    deinit { source.cancel() }
}
