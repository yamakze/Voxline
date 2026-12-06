import SwiftUI
import VoxlineCore
import VoxlineTranslation

public struct ChangeCloudTranscriptionServiceSheet: View {
    let task: ProcessingTask
    let onCommit: (ProcessingTask) throws -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var store = CloudTranscriptionServiceStore.shared
    @State private var selectedServiceID: UUID?
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var showManageServices = false

    public init(task: ProcessingTask, onCommit: @escaping (ProcessingTask) throws -> Void) {
        self.task = task
        self.onCommit = onCommit
    }

    private var currentTranscription: TranscriptionSettings { task.parameters.transcription }
    private var currentCloud: CloudTranscriptionConfiguration? { currentTranscription.cloud }
    private var isTaskRunning: Bool { task.items.contains { if case .running = $0.status { true } else { false } } }
    private var selectedService: CloudTranscriptionServiceConfig? { selectedServiceID.flatMap { id in store.services.first { $0.id == id } } }

    public var body: some View {
        NavigationStack {
            Form {
                if isTaskRunning {
                    Section {
                        Text(L("任务正在处理中，不可更换转写服务。请先等待当前操作结束或取消处理。")).font(.callout).foregroundStyle(.orange)
                    }
                }
                Section(L("当前转写配置")) {
                    if let currentCloud {
                        let name = store.services.first { $0.id == currentCloud.serviceID }?.name ?? L("未在本机配置的服务")
                        LabeledContent(L("当前服务"), value: name)
                        LabeledContent(L("转写模型"), value: currentTranscription.modelID)
                        LabeledContent(L("API 地址"), value: currentCloud.baseURL.absoluteString)
                    } else {
                        LabeledContent(L("当前转写"), value: L("本地 WhisperKit"))
                    }
                    LabeledContent(L("语言识别"), value: currentTranscription.languageMode == .specified ? (currentTranscription.languageCode ?? L("未指定")) : L("自动识别"))
                }
                Section(L("目标转写服务")) {
                    if store.services.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(L("本机尚未配置任何云端转写服务。")).font(.callout).foregroundStyle(.secondary)
                            Button(L("配置转写服务…")) { showManageServices = true }.buttonStyle(.bordered)
                        }
                    } else {
                        Picker(L("选择新服务"), selection: $selectedServiceID) {
                            Text(L("请选择服务")).tag(nil as UUID?)
                            ForEach(store.services) { Text($0.name).tag(Optional($0.id)) }
                        }
                        if let service = selectedService {
                            LabeledContent(L("模型"), value: service.modelID)
                            LabeledContent(L("API 地址"), value: service.baseURL.absoluteString)
                            Text(service.id == currentCloud?.serviceID
                                 ? L("所选服务与当前已绑定的服务相同。")
                                 : L("更换后将保留已有转写成果与人工校对，后续未转写的音频将使用新配置。"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Button(L("管理转写服务…")) { showManageServices = true }.font(.caption)
                    }
                }
                if let errorMessage { Section { Text(errorMessage).font(.callout).foregroundStyle(.red) } }
            }
            .formStyle(.grouped)
            .navigationTitle(L("更换转写服务"))
            #if os(macOS)
            .frame(minWidth: 460, minHeight: 380)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("取消")) { dismiss() }.disabled(isSaving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("确认更换"), action: applyChange)
                        .buttonStyle(.borderedProminent).disabled(isSaving || isTaskRunning || selectedServiceID == nil)
                }
            }
            .sheet(isPresented: $showManageServices) { CloudTranscriptionServicesSettingsView(referencedSettings: currentTranscription) }
        }
    }

    private func applyChange() {
        guard let service = selectedService else { return }
        isSaving = true; errorMessage = nil
        do {
            var updated = task
            let languageCode = currentTranscription.languageMode == .specified ? currentTranscription.languageCode : nil
            var parameters = updated.parameters
            parameters.transcription = try service.settings(languageCode: languageCode)
            try updated.updateParameters(parameters)
            try onCommit(updated)
            isSaving = false
            dismiss()
        } catch {
            isSaving = false
            errorMessage = error.localizedDescription
        }
    }
}
