import SwiftUI
import VoxlineCore
import VoxlineTranslation

public struct TranslationServicesSettingsView: View {
    private let store = TranslationServiceStore.shared
    private var onBindService: ((TranslationServiceConfig) throws -> Void)?
    private var referencedService: TranslationServiceConfig?

    public init(referencedSettings: TranslationSettings? = nil, onBindService: ((TranslationServiceConfig) throws -> Void)? = nil) {
        self.onBindService = onBindService
        if let api = referencedSettings?.api, let id = api.serviceID, let settings = referencedSettings {
            referencedService = .init(id: id, name: api.modelID, baseURL: api.baseURL, modelID: api.modelID,
                                      batchSize: settings.batchSize, systemPrompt: api.systemPrompt,
                                      useJSONObjectFormat: api.useJSONObjectFormat, enableContextBrief: api.enableContextBrief)
        }
    }

    public var body: some View {
        ServiceListScaffold(
            title: L("翻译服务"), macTitle: L("翻译服务"),
            emptyTitle: L("尚未配置翻译服务"), emptyDescription: L("配置 OpenAI 兼容接口或本地模型服务以启用字幕翻译。"),
            emptyIcon: "character.bubble", addButtonTitle: L("添加翻译服务"),
            referencedBannerText: L("当前任务引用的服务尚未在此设备配置"),
            deleteTitle: L("删除翻译服务？"), errorTitle: L("无法更新翻译服务"),
            icon: "character.book.closed", tint: .teal, store: store, referencedService: referencedService,
            onBindService: onBindService
        ) { ServiceEditor(.translation($0)) }
    }
}
