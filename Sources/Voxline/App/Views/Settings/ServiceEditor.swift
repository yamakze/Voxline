import SwiftUI
import VoxlineCore
import VoxlineTranslation

struct TranslationOptions<BatchSize: View>: View {
    @Binding var prompt: String
    @Binding var useJSONObjectFormat: Bool
    @Binding var enableContextBrief: Bool
    @ViewBuilder let batchSize: () -> BatchSize
    @State private var expanded = false

    var body: some View {
        DisclosureToggleRow(title: L("高级选项"), isExpanded: $expanded)
        if expanded {
            LabeledContent(L("每批字幕数")) {
                batchSize().multilineTextAlignment(.trailing)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
            }
            Toggle(L("译前生成全局简报与术语表"), isOn: $enableContextBrief)
            Toggle(L("强制 JSON 对象输出"), isOn: $useJSONObjectFormat)
            LabeledContent(L("系统提示词")) {
                VStack(alignment: .trailing, spacing: 4) {
                    BorderedTextEditor(text: $prompt, minHeight: 75, font: .callout)
                    Button(L("恢复默认")) { prompt = TranslationSettings.defaultSystemPrompt }
                        .buttonStyle(.borderless).font(.caption)
                }
            }
        }
    }
}

private extension CloudTranscriptionProtocol {
    var preset: (url: String, model: String, nameHint: String, modelHint: String) {
        switch self {
        case .audioTranscriptions:
            ("https://api.openai.com/v1", "whisper-1", L("例如 OpenAI / Groq / 自建 Whisper"), L("例如 whisper-1 / whisper-large-v3-turbo"))
        case .openAIDiarize:
            ("https://api.openai.com/v1", "gpt-4o-transcribe-diarize", L("例如 OpenAI 说话人转写"), L("例如 gpt-4o-transcribe-diarize"))
        case .deepgram:
            ("https://api.deepgram.com/v1", "nova-3", L("例如 Deepgram"), L("例如 nova-3"))
        case .elevenLabs:
            ("https://api.elevenlabs.io/v1", "scribe_v2", L("例如 ElevenLabs"), L("例如 scribe_v2"))
        case .geminiAudioChat:
            ("https://generativelanguage.googleapis.com/v1beta/openai", "gemini-2.5-flash", L("例如 Google Gemini"), L("例如 gemini-2.5-flash"))
        case .qwenDashScope:
            ("https://dashscope.aliyuncs.com/api/v1", "qwen3-asr-flash", L("例如 阿里百炼 / 通义千问"), L("例如 qwen3-asr-flash"))
        }
    }
}

struct ServiceEditor: View {
    enum Target {
        case transcription(CloudTranscriptionServiceConfig?)
        case translation(TranslationServiceConfig?)
    }

    private let target: Target
    private let id: UUID
    private let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var protocolKind: CloudTranscriptionProtocol = .audioTranscriptions
    @State private var name: String
    @State private var address: String
    @State private var model: String
    @State private var batchSize = String(TranslationSettings.defaultBatchSize)
    @State private var prompt = TranslationSettings.defaultSystemPrompt
    @State private var useJSONObjectFormat = false
    @State private var enableContextBrief = false
    @State private var key = ""
    @State private var loadingKey: Bool
    @State private var keyReadFailed = false
    @State private var saving = false
    @State private var errorMessage: String?
    @State private var successMessage: String?
    @State private var connection: Task<Void, Never>?

    init(_ target: Target) {
        self.target = target
        let original: (any ServiceDisplay)?
        let defaultModel: String
        switch target {
        case .transcription(let service):
            original = service
            title = service == nil ? L("添加转写服务") : L("编辑转写服务")
            let kind = service?.protocolKind ?? .audioTranscriptions
            _protocolKind = State(initialValue: kind)
            defaultModel = kind.preset.model
            _loadingKey = State(initialValue: CloudTranscriptionServiceStore.shared.services.contains { $0.id == service?.id })
        case .translation(let service):
            original = service
            title = service == nil ? L("添加翻译服务") : L("编辑翻译服务")
            defaultModel = "gpt-4o-mini"
            if let service {
                _batchSize = State(initialValue: String(service.batchSize))
                _prompt = State(initialValue: service.systemPrompt)
                _useJSONObjectFormat = State(initialValue: service.useJSONObjectFormat)
                _enableContextBrief = State(initialValue: service.enableContextBrief)
            }
            _loadingKey = State(initialValue: TranslationServiceStore.shared.services.contains { $0.id == service?.id })
        }
        id = original?.id ?? UUID()
        _name = State(initialValue: original?.name ?? "")
        _address = State(initialValue: original?.baseURL.absoluteString ?? CloudTranscriptionProtocol.audioTranscriptions.preset.url)
        _model = State(initialValue: original?.modelID ?? defaultModel)
    }

    private var speech: Bool { if case .transcription = target { true } else { false } }
    private var busy: Bool { saving || loadingKey || connection != nil }
    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ModalSheetScaffold(title: title, icon: speech ? "waveform" : "character.book.closed",
                           width: speech ? 480 : 500, minHeight: speech ? 400 : 480, maxHeight: speech ? nil : 660) {
            Form {
                Section(L("服务接入")) {
                    if speech {
                        Picker(L("预设协议"), selection: $protocolKind) {
                            ForEach(CloudTranscriptionProtocol.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        .onChange(of: protocolKind) { old, new in
                            if model.isEmpty || model == old.preset.model { model = new.preset.model }
                            if address.isEmpty || address == old.preset.url { address = new.preset.url }
                        }
                    }
                    TextField(L("名称"), text: $name, prompt: Text(speech ? protocolKind.preset.nameHint : L("例如 OpenAI / DeepSeek / Ollama")))
                    TextField(speech ? L("API 根地址") : L("接口地址"), text: $address, prompt: Text(protocolKind.preset.url))
                        #if os(iOS)
                        .keyboardType(.URL)
                        #endif
                    TextField(speech ? L("转写模型") : L("模型"), text: $model, prompt: Text(speech ? protocolKind.preset.modelHint : "gpt-4o-mini"))
                    if loadingKey { ProgressView(L("正在读取密钥…")) }
                    else { PasswordVisibilityField(L("API 密钥（选填）"), text: $key) }
                    if keyReadFailed { Button(L("重新读取密钥")) { Task { await loadKey() } } }
                    if !speech {
                        TranslationOptions(prompt: $prompt, useJSONObjectFormat: $useJSONObjectFormat,
                                           enableContextBrief: $enableContextBrief) { TextField("", text: $batchSize) }
                    }
                }
                #if os(iOS)
                if !speech { Section { HStack { connectionControls } } }
                #endif
                if let errorMessage { Section { InlineBanner(errorMessage, tone: .error, icon: "exclamationmark.circle") } }
                if let successMessage { Section { Label(successMessage, systemImage: "checkmark.circle").font(.caption).foregroundStyle(.green) } }
            }
            .formStyle(.grouped).disabled(loadingKey || saving)
            #if os(iOS)
            .autocorrectionDisabled().textInputAutocapitalization(.never)
            #endif
        } footerLeading: {
            #if os(macOS)
            if !speech { connectionControls }
            #else
            cancelButton
            #endif
        } footerTrailing: {
            #if os(macOS)
            cancelButton.keyboardShortcut(.cancelAction)
            #endif
            Button(L("保存"), action: save).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(busy || (speech && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
        }
        .interactiveDismissDisabled(saving || connection != nil)
        .onDisappear { connection?.cancel() }
        .task { if loadingKey { await loadKey() } }
    }

    private var cancelButton: some View {
        Button(L("取消")) { connection?.cancel(); dismiss() }.disabled(saving)
    }

    @ViewBuilder private var connectionControls: some View {
        Button(L("测试连接")) {
            errorMessage = nil
            successMessage = nil
            connection = Task {
                defer { connection = nil }
                do { successMessage = try await TranslationServiceStore.shared.testConnection(service: translationConfig(), apiKey: trimmedKey) }
                catch { errorMessage = error.localizedDescription }
            }
        }.disabled(busy)
        if let connection {
            ProgressView().controlSize(.small)
            Button(L("取消测试")) { connection.cancel() }.buttonStyle(.borderless).font(.caption)
        }
    }

    private func loadKey() async {
        loadingKey = true
        defer { loadingKey = false }
        do {
            switch target {
            case .transcription: key = try await CloudTranscriptionServiceStore.shared.editingAPIKey(serviceID: id)
            case .translation: key = try await TranslationServiceStore.shared.editingAPIKey(serviceID: id)
            }
            keyReadFailed = false
            errorMessage = nil
        } catch {
            keyReadFailed = true
            errorMessage = error.localizedDescription
        }
    }

    private var baseURL: URL {
        get throws {
            guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw TranslationServiceError.invalidBaseURL }
            return url
        }
    }

    private func translationConfig() throws -> TranslationServiceConfig {
        guard let size = Int(batchSize.trimmingCharacters(in: .whitespacesAndNewlines)), size > 0 else {
            throw DomainValidationError.invalidTranslationBatchSize
        }
        let config = TranslationServiceConfig(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: try baseURL, modelID: model.trimmingCharacters(in: .whitespacesAndNewlines),
            batchSize: size, systemPrompt: prompt,
            useJSONObjectFormat: useJSONObjectFormat, enableContextBrief: enableContextBrief)
        try config.validate()
        return config
    }

    private func save() {
        guard !keyReadFailed || !trimmedKey.isEmpty else {
            errorMessage = L("旧密钥尚未读取，重试读取或填写新密钥后再保存。")
            return
        }
        saving = true
        Task {
            defer { saving = false }
            do {
                switch target {
                case .transcription:
                    let input = model.trimmingCharacters(in: .whitespacesAndNewlines)
                    let service = CloudTranscriptionServiceConfig(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                        baseURL: try baseURL, modelID: input.isEmpty ? protocolKind.preset.model : input, protocolKind: protocolKind)
                    try await CloudTranscriptionServiceStore.shared.addOrUpdate(service, apiKey: key)
                case .translation:
                    try await TranslationServiceStore.shared.addOrUpdate(translationConfig(), apiKey: key)
                }
                dismiss()
            } catch { errorMessage = error.localizedDescription }
        }
    }
}
