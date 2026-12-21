import SwiftUI
import VoxlineCore
import VoxlineTranslation

public struct CloudTranscriptionServicesSettingsView: View {
    private let store = CloudTranscriptionServiceStore.shared
    private var referencedService: CloudTranscriptionServiceConfig?

    public init(referencedSettings: TranscriptionSettings? = nil) {
        if let cloud = referencedSettings?.cloud {
            referencedService = .init(id: cloud.serviceID, name: L("云端转写"), baseURL: cloud.baseURL,
                                      modelID: referencedSettings?.modelID ?? "whisper-1", protocolKind: cloud.protocolKind)
        }
    }

    public var body: some View {
        ServiceListScaffold(
            title: L("云端转写服务"), macTitle: L("云端转写"),
            emptyTitle: L("尚未配置云端转写服务"), emptyDescription: L("添加兼容接口以启用云端转写"),
            emptyIcon: "waveform.badge.mic", addButtonTitle: L("添加转写服务"),
            referencedBannerText: L("当前任务引用的转写服务尚未在此设备配置"),
            deleteTitle: L("删除转写服务？"), errorTitle: L("无法删除转写服务"),
            icon: "waveform", tint: .purple, store: store, referencedService: referencedService,
            protocolLabel: { $0.protocolKind.label }
        ) { ServiceEditor(.transcription($0)) }
    }
}
