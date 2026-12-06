import SwiftUI
import VoxlineCore
import VoxlineTranslation

public struct CloudTranscriptionServicesSettingsView: View {
    @State private var store = CloudTranscriptionServiceStore.shared
    @State private var isAddingService = false
    @State private var editingService: CloudTranscriptionServiceConfig?
    @State private var errorMessage: String?
    @State private var deletingService: CloudTranscriptionServiceConfig?
    private var referencedService: CloudTranscriptionServiceConfig?

    public init(referencedSettings: TranscriptionSettings? = nil) {
        if let cloud = referencedSettings?.cloud {
            referencedService = .init(id: cloud.serviceID, name: L("云端转写"), baseURL: cloud.baseURL,
                                      modelID: referencedSettings?.modelID ?? "whisper-1", protocolKind: cloud.protocolKind)
        }
    }

    public var body: some View {
        let showRef = referencedService.map { ref in !store.services.contains { $0.id == ref.id } } ?? false
        ServiceListScaffold(
            title: L("云端转写服务"), macTitle: L("云端转写"),
            emptyTitle: L("尚未配置云端转写服务"), emptyDescription: L("添加兼容接口以启用云端转写"),
            emptyIcon: "waveform.badge.mic", addButtonTitle: L("添加转写服务"),
            referencedBannerText: showRef ? L("当前任务引用的转写服务尚未在此设备配置") : nil,
            services: store.services, isLoading: store.isLoading, isSaving: store.isSaving, storeError: store.errorMessage,
            onRetryLoad: { Task { await store.load() } },
            onConfigureReferenced: { editingService = referencedService },
            onAdd: { isAddingService = true }
        ) { service in
            ServiceCardRow(
                icon: "waveform", tint: .purple, name: service.name,
                urlString: service.baseURL.absoluteString, hasCredential: store.credentialPresence[service.id] == true
            ) {
                Text(service.protocolKind.label).font(.caption2)
                    .padding(.horizontal, 6).padding(.vertical, 2).background(Color.blue.opacity(0.12), in: .capsule)
                Text(service.modelID).font(.caption2.monospaced())
                    .padding(.horizontal, 6).padding(.vertical, 2).background(Color.secondary.opacity(0.12), in: .capsule)
            } actions: {
                Button(L("编辑")) { editingService = service }.buttonStyle(.bordered).controlSize(.small)
                Button(L("删除"), role: .destructive) { deletingService = service }
                    .buttonStyle(.borderless).foregroundStyle(.red).controlSize(.small)
            }
        }
        .sheet(isPresented: $isAddingService) { CloudTranscriptionServiceEditorModal(service: nil, store: store) }
        .sheet(item: $editingService) { CloudTranscriptionServiceEditorModal(service: $0, store: store) }
        .confirmationDialog(L("删除转写服务？"), isPresented: Binding(get: { deletingService != nil }, set: { if !$0 { deletingService = nil } }), titleVisibility: .visible) {
            Button(L("删除服务与本地密钥"), role: .destructive) {
                guard let service = deletingService else { return }
                Task {
                    do { try await store.remove(id: service.id); deletingService = nil }
                    catch { errorMessage = error.localizedDescription }
                }
            }
            Button(L("取消"), role: .cancel) { deletingService = nil }
        } message: { Text(L("将从本设备删除该服务配置及钥匙串密钥。")) }
        .errorAlert(L("服务操作失败"), message: $errorMessage)
    }
}

private struct CloudTranscriptionServiceEditorModal: View {
    let original: CloudTranscriptionServiceConfig?
    let store: CloudTranscriptionServiceStore
    @Environment(\.dismiss) private var dismiss

    @State private var protocolKind: CloudTranscriptionProtocol
    @State private var name: String
    @State private var baseURLString: String
    @State private var modelID: String
    @State private var apiKey = ""
    @State private var errorMessage: String?
    @State private var isLoadingKey: Bool
    @State private var isSaving = false
    @State private var keyReadFailed = false

    init(service: CloudTranscriptionServiceConfig?, store: CloudTranscriptionServiceStore) {
        self.original = service; self.store = store
        let proto = service?.protocolKind ?? .audioTranscriptions
        _protocolKind = State(initialValue: proto)
        _name = State(initialValue: service?.name ?? "")
        _baseURLString = State(initialValue: service?.baseURL.absoluteString ?? Self.defaultURL(for: proto))
        _modelID = State(initialValue: service?.modelID ?? Self.defaultModel(for: proto))
        _isLoadingKey = State(initialValue: service.map { s in store.services.contains { $0.id == s.id } } ?? false)
    }

    private static func defaultURL(for proto: CloudTranscriptionProtocol) -> String {
        switch proto {
        case .audioTranscriptions: "https://api.openai.com/v1"
        case .geminiAudioChat: "https://generativelanguage.googleapis.com/v1beta/openai"
        case .qwenAudioChat: "https://dashscope.aliyuncs.com/compatible-mode/v1"
        }
    }

    private static func defaultModel(for proto: CloudTranscriptionProtocol) -> String {
        switch proto {
        case .audioTranscriptions: "whisper-1"
        case .geminiAudioChat: "gemini-2.5-flash"
        case .qwenAudioChat: "qwen3-asr-flash"
        }
    }

    private var isSaveDisabled: Bool {
        isSaving || isLoadingKey || (keyReadFailed && apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ModalSheetScaffold(
            title: original == nil ? L("添加转写服务") : L("编辑转写服务"),
            icon: "waveform", width: 480, minHeight: 400
        ) {
            editorForm
        } footerLeading: {
            #if os(iOS)
            Button(L("取消")) { dismiss() }.disabled(isSaving)
            #endif
        } footerTrailing: {
            #if os(macOS)
            Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(isSaving)
            #endif
            Button(L("保存"), action: save).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(isSaveDisabled)
        }
        .interactiveDismissDisabled(isSaving)
        .task { await loadSavedKeyIfNeeded() }
    }

    private var editorForm: some View {
        Form {
            Section(L("服务接入")) {
                Picker(L("预设协议"), selection: $protocolKind) {
                    ForEach(CloudTranscriptionProtocol.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .onChange(of: protocolKind) { oldProto, newProto in
                    guard oldProto != newProto else { return }
                    if modelID.isEmpty || modelID == Self.defaultModel(for: oldProto) { modelID = Self.defaultModel(for: newProto) }
                    if baseURLString.isEmpty || baseURLString == Self.defaultURL(for: oldProto) { baseURLString = Self.defaultURL(for: newProto) }
                }
                TextField(L("名称"), text: $name, prompt: Text(placeholderName))
                TextField(L("API 根地址"), text: $baseURLString, prompt: Text(Self.defaultURL(for: protocolKind)))
                    #if os(iOS)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    #endif
                TextField(L("转写模型"), text: $modelID, prompt: Text(placeholderModel))
                    #if os(iOS)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    #endif
                if isLoadingKey { ProgressView(L("正在从钥匙串安全读取密钥…")).font(.caption) }
                else { PasswordVisibilityField(L("API 密钥（选填）"), text: $apiKey) }
                if keyReadFailed { Text(L("未能读取已存密钥，可重新输入更新。")).font(.caption2).foregroundStyle(.orange) }
            }
            if let errorMessage { Section { Text(errorMessage).font(.caption).foregroundStyle(.red) } }
        }
        .formStyle(.grouped)
    }

    private var placeholderName: String {
        switch protocolKind {
        case .audioTranscriptions: L("例如 OpenAI / 自建 Whisper")
        case .geminiAudioChat: L("例如 Google Gemini")
        case .qwenAudioChat: L("例如 阿里百炼 / 通义千问")
        }
    }

    private var placeholderModel: String {
        switch protocolKind {
        case .audioTranscriptions: L("例如 whisper-1 / 自建模型名")
        case .geminiAudioChat: L("例如 gemini-2.5-flash")
        case .qwenAudioChat: L("例如 qwen3-asr-flash")
        }
    }

    private func loadSavedKeyIfNeeded() async {
        guard let original, isLoadingKey else { return }
        do { apiKey = try await store.editingAPIKey(serviceID: original.id) } catch { keyReadFailed = true }
        isLoadingKey = false
    }

    private func save() {
        guard let url = URL(string: baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host?.isEmpty == false else {
            errorMessage = L("请输入有效的 HTTP 或 HTTPS API 根地址。"); return
        }
        let rawModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalModel = rawModel.isEmpty ? Self.defaultModel(for: protocolKind) : rawModel
        guard !finalModel.isEmpty else { errorMessage = L("请输入转写模型 ID。"); return }
        let config = CloudTranscriptionServiceConfig(
            id: original?.id ?? UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: url, modelID: finalModel, protocolKind: protocolKind
        )
        do { _ = try config.settings() } catch { errorMessage = error.localizedDescription; return }
        isSaving = true; errorMessage = nil
        Task {
            defer { isSaving = false }
            do { try await store.addOrUpdate(config, apiKey: apiKey); dismiss() }
            catch { errorMessage = error.localizedDescription }
        }
    }
}
