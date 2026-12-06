import SwiftUI
import VoxlineCore
import VoxlineTranslation

public struct TranslationServicesSettingsView: View {
    @State private var store = TranslationServiceStore.shared
    @State private var isAddingService = false
    @State private var editingService: TranslationServiceConfig?
    @State private var errorMessage: String?
    @State private var deletingService: TranslationServiceConfig?
    private var onBindService: ((TranslationServiceConfig) throws -> Void)?
    private var referencedService: TranslationServiceConfig?

    public init(referencedSettings: TranslationSettings? = nil, onBindService: ((TranslationServiceConfig) throws -> Void)? = nil) {
        self.onBindService = onBindService
        if let api = referencedSettings?.api, let id = api.serviceID, let settings = referencedSettings {
            referencedService = .init(id: id, name: api.modelID, baseURL: api.baseURL, modelID: api.modelID,
                                      batchSize: settings.batchSize, systemPrompt: api.systemPrompt)
        }
    }

    public var body: some View {
        let showRef = referencedService.map { ref in !store.services.contains { $0.id == ref.id } } ?? false
        ServiceListScaffold(
            title: L("翻译服务"), macTitle: L("翻译服务"),
            emptyTitle: L("尚未配置翻译服务"), emptyDescription: L("配置 OpenAI 兼容接口或本地模型服务以启用字幕翻译。"),
            emptyIcon: "character.bubble", addButtonTitle: L("添加翻译服务"),
            referencedBannerText: showRef ? L("当前任务引用的服务尚未在此设备配置") : nil,
            services: store.services, isLoading: store.isLoading, isSaving: store.isSaving, storeError: store.errorMessage,
            onRetryLoad: { Task { await store.load() } },
            onConfigureReferenced: { editingService = referencedService },
            onAdd: { isAddingService = true }
        ) { service in
            ServiceCardRow(
                icon: "character.book.closed", tint: .teal, name: service.name,
                urlString: service.baseURL.absoluteString, hasCredential: store.credentialPresence[service.id] == true
            ) {
                Text(service.modelID).font(.caption2.monospaced())
                    .padding(.horizontal, 6).padding(.vertical, 2).background(Color.secondary.opacity(0.12), in: .capsule)
            } actions: {
                if let onBindService {
                    Button(referencedService?.id == service.id ? L("已绑定") : L("使用")) {
                        do { try onBindService(service) } catch { errorMessage = error.localizedDescription }
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(referencedService?.id == service.id || store.isLoading || store.isSaving)
                }
                Button(L("编辑")) { editingService = service }.buttonStyle(.bordered).controlSize(.small)
                Button(L("删除"), role: .destructive) { deletingService = service }
                    .buttonStyle(.borderless).foregroundStyle(.red).controlSize(.small)
            }
        }
        .sheet(isPresented: $isAddingService) {
            ServiceEditorModal(service: nil, store: store) { try await store.addOrUpdate($0, apiKey: $1) }
        }
        .sheet(item: $editingService) { service in
            ServiceEditorModal(service: service, store: store) { try await store.addOrUpdate($0, apiKey: $1) }
        }
        .confirmationDialog(L("删除翻译服务？"), isPresented: Binding(get: { deletingService != nil }, set: { if !$0 { deletingService = nil } }), titleVisibility: .visible) {
            Button(L("删除服务与本地密钥"), role: .destructive) {
                guard let service = deletingService else { return }
                Task {
                    do { try await store.remove(id: service.id); deletingService = nil }
                    catch { errorMessage = error.localizedDescription }
                }
            }
            Button(L("取消"), role: .cancel) { deletingService = nil }
        } message: { Text(L("将从本设备删除该服务配置及钥匙串密钥。")) }
        .errorAlert(L("服务配置未修改"), message: $errorMessage)
    }
}

private struct ServiceEditorModal: View {
    let original: TranslationServiceConfig?
    let store: TranslationServiceStore
    let onSave: (TranslationServiceConfig, String) async throws -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var baseURLString: String
    @State private var modelID: String
    @State private var batchSizeText: String
    @State private var systemPrompt: String
    @State private var apiKey = ""
    @State private var errorMessage: String?
    @State private var isTesting = false
    @State private var testSuccessMessage: String?
    @State private var isLoadingKey: Bool
    @State private var isSaving = false
    @State private var keyReadFailed = false
    @State private var connectionTask: Task<Void, Never>?
    @State private var isAdvancedExpanded = false

    init(service: TranslationServiceConfig?, store: TranslationServiceStore,
         onSave: @escaping (TranslationServiceConfig, String) async throws -> Void) {
        self.original = service; self.store = store; self.onSave = onSave
        _name = State(initialValue: service?.name ?? "")
        _baseURLString = State(initialValue: service?.baseURL.absoluteString ?? "https://api.openai.com/v1")
        _modelID = State(initialValue: service?.modelID ?? "gpt-4o-mini")
        _batchSizeText = State(initialValue: String(service?.batchSize ?? TranslationSettings.defaultBatchSize))
        _systemPrompt = State(initialValue: service?.systemPrompt ?? TranslationSettings.defaultSystemPrompt)
        _isLoadingKey = State(initialValue: service.map { s in store.services.contains { $0.id == s.id } } ?? false)
    }

    var body: some View {
        ModalSheetScaffold(
            title: original == nil ? L("添加翻译服务") : L("编辑翻译服务"),
            icon: "character.book.closed", width: 500, minHeight: 480, maxHeight: 620
        ) {
            editorForm
        } footerLeading: {
            #if os(macOS)
            Button(L("测试连接"), action: testConnection).disabled(isTesting || isLoadingKey || isSaving)
            if isTesting {
                ProgressView().controlSize(.small)
                Button(L("取消测试")) { connectionTask?.cancel() }.buttonStyle(.borderless).font(.caption)
            }
            #else
            Button(L("取消")) { connectionTask?.cancel(); dismiss() }.disabled(isSaving)
            #endif
        } footerTrailing: {
            #if os(macOS)
            Button(L("取消")) { connectionTask?.cancel(); dismiss() }.keyboardShortcut(.cancelAction).disabled(isSaving)
            #endif
            Button(L("保存"), action: saveService)
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(isSaving || isLoadingKey || isTesting)
        }
        #if os(iOS)
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        #endif
        .interactiveDismissDisabled(isSaving || isTesting)
        .onDisappear { connectionTask?.cancel() }
        .task { await loadCredential() }
    }

    private var editorForm: some View {
        Form {
            Section(L("服务接入")) {
                TextField(L("名称"), text: $name, prompt: Text(L("例如 OpenAI / DeepSeek")))
                TextField(L("接口地址"), text: $baseURLString, prompt: Text("https://api.openai.com/v1"))
                TextField(L("模型"), text: $modelID, prompt: Text("gpt-4o-mini"))
                PasswordVisibilityField(L("API 密钥（选填）"), text: $apiKey)
                DisclosureToggleRow(title: L("高级选项"), isExpanded: $isAdvancedExpanded)
                if isAdvancedExpanded {
                    LabeledContent(L("每批字幕数")) {
                        TextField("", text: $batchSizeText).multilineTextAlignment(.trailing)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                    }
                    LabeledContent {
                        VStack(alignment: .trailing, spacing: 4) {
                            BorderedTextEditor(text: $systemPrompt, minHeight: 75, font: .callout)
                            Button(L("恢复默认")) { systemPrompt = TranslationSettings.defaultSystemPrompt }
                                .buttonStyle(.borderless).font(.caption).foregroundStyle(.tint)
                        }
                    } label: { Text(L("系统提示词")) }
                }
            }
            #if os(iOS)
            Section {
                HStack {
                    Button(L("测试连接"), action: testConnection).disabled(isTesting || isLoadingKey || isSaving)
                    if isTesting {
                        Spacer(); ProgressView().controlSize(.small)
                        Button(L("取消测试")) { connectionTask?.cancel() }.buttonStyle(.borderless).font(.caption)
                    }
                }
            }
            #endif
            if isLoadingKey { Section { ProgressView(L("正在读取密钥…")) } }
            if keyReadFailed { Section { Button(L("重新读取密钥")) { Task { await loadCredential() } } } }
            if let errorMessage { Section { InlineBanner(errorMessage, tone: .error, icon: "exclamationmark.circle") } }
            if let testSuccessMessage {
                Section {
                    Label(testSuccessMessage, systemImage: "checkmark.circle").font(.caption).foregroundStyle(.green)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(isLoadingKey || isSaving)
    }

    private func buildConfig() throws -> TranslationServiceConfig {
        guard let url = URL(string: baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw TranslationServiceError.invalidBaseURL
        }
        guard let batchSize = Int(batchSizeText.trimmingCharacters(in: .whitespacesAndNewlines)), batchSize > 0 else {
            throw DomainValidationError.invalidTranslationBatchSize
        }
        let config = TranslationServiceConfig(
            id: original?.id ?? UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: url, modelID: modelID.trimmingCharacters(in: .whitespacesAndNewlines),
            batchSize: batchSize, systemPrompt: systemPrompt
        )
        try config.validate()
        return config
    }

    private func testConnection() {
        errorMessage = nil; testSuccessMessage = nil; isTesting = true
        connectionTask = Task {
            defer { isTesting = false; connectionTask = nil }
            do { testSuccessMessage = try await store.testConnection(service: try buildConfig(), apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines)) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    private func saveService() {
        guard !keyReadFailed || !apiKey.isEmpty else { errorMessage = L("旧密钥尚未读取，重试读取或填写新密钥后再保存。"); return }
        isSaving = true
        Task {
            defer { isSaving = false }
            do { try await onSave(try buildConfig(), apiKey); dismiss() }
            catch { errorMessage = error.localizedDescription }
        }
    }

    private func loadCredential() async {
        guard let original, store.services.contains(where: { $0.id == original.id }) else { return }
        isLoadingKey = true; defer { isLoadingKey = false }
        do { apiKey = try await store.editingAPIKey(serviceID: original.id); keyReadFailed = false; errorMessage = nil }
        catch { keyReadFailed = true; errorMessage = error.localizedDescription }
    }
}
