import SwiftUI
import VoxlineCore
import VoxlineWhisperKit
import VoxlineTinyASR
#if os(macOS)
import AppKit
#endif

extension TinyASRPack {
    @MainActor var languageNames: String { languages.map(LanguagePicker.name).joined(separator: " / ") }
}

extension TinyASRModelManager {
    func resourceStatus(for pack: TinyASRPack) -> ResourceStatus {
        if installed.contains(pack.id) { return .ready }
        if downloading == pack.id { return .progress(L("下载中…"), cancel: cancel) }
        return .download(size: ByteCountFormatter.string(fromByteCount: Int64(pack.bytes), countStyle: .file),
                         retry: packFailure?.id == pack.id, disabled: hasActiveDownloads) { self.install(pack) }
    }
}

extension ModelManager {
    func resourceStatus(for model: WhisperModelDescriptor) -> ResourceStatus {
        let id = model.id
        if deletingModels.contains(id) { return .progress(L("正在删除…")) }
        let status = status(for: id)
        switch status {
        case .ready: return .ready
        case .downloading(let component, let progress):
            return .progress("\(component) \(progress.formatted(.percent.precision(.fractionLength(0))))") { self.cancelDownload(modelID: id) }
        case .checking: return .progress(L("校验中…")) { self.cancelDownload(modelID: id) }
        case .cancelling: return .progress(L("正在取消…"))
        case .notDownloaded, .cancelled, .failed, .corrupted:
            return .download(size: String(format: L("约 %.0f MB"), locale: .current, model.expectedSizeMB),
                             retry: status.failureReason != nil, disabled: isOperating) { self.download(modelID: id) }
        }
    }
}

extension ModelStatus {
    var failureReason: String? {
        switch self {
        case .failed(let reason), .corrupted(let reason): reason
        default: nil
        }
    }
}

public struct ModelManagementView: View {
    private enum DeletionTarget {
        case whisper(WhisperModelDescriptor)
        case tinyASR(TinyASRPack)
    }

    @State private var modelManager = ModelManager.shared
    @State private var tinyASR = TinyASRModelManager.shared
    @State private var pendingDeletion: DeletionTarget?

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let error = modelManager.storageError ?? tinyASR.storageError { InlineBanner(error) }
                StorageGroup(title: "TinyASR", count: TinyASRPack.all.count,
                             size: ByteCountFormatter.string(fromByteCount: tinyASR.bytes, countStyle: .file)) {
                    VStack(spacing: 0) {
                        ForEach(TinyASRPack.all) { pack in
                            ModelRow(title: pack.languageNames, status: tinyASR.resourceStatus(for: pack),
                                     error: tinyASR.packFailure.flatMap { $0.id == pack.id ? $0.message : nil },
                                     busy: tinyASR.hasActiveDownloads) {
                                pendingDeletion = .tinyASR(pack)
                            }
                        }
                    }
                }
                StorageGroup(title: L("WhisperKit"), count: ModelManager.availableModels.count,
                             size: ByteCountFormatter.string(fromByteCount: modelManager.totalDiskUsage(), countStyle: .file)) {
                    VStack(spacing: 0) {
                        ForEach(ModelManager.availableModels) { model in
                            let id = model.id
                            let status = modelManager.status(for: id)
                            let usage = modelManager.diskUsage[id] ?? 0
                            ModelRow(title: model.name, status: modelManager.resourceStatus(for: model),
                                     error: modelManager.deletionErrors[id] ?? status.failureReason,
                                     busy: modelManager.isOperating,
                                     model: model, directory: modelManager.modelDirectories[id], usage: usage) {
                                pendingDeletion = .whisper(model)
                            }
                        }
                    }
                }
                #if os(macOS)
                if let directory = modelManager.modelDirectories.values.first?.deletingLastPathComponent() {
                    Button(L("打开目录"), systemImage: "folder") { NSWorkspace.shared.open(directory) }
                        .buttonStyle(.bordered).controlSize(.small).help(L("在访达中打开模型存储目录"))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                #endif
            }
            #if os(macOS)
            .frame(maxWidth: SettingsWidth.management).padding(24).frame(maxWidth: .infinity)
            #else
            .padding(.horizontal, 16).padding(.vertical, 12)
            #endif
        }
        #if os(iOS)
        .background(Color(.systemGroupedBackground))
        .navigationTitle(L("模型管理")).navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(L("删除模型文件？"), isPresented: deleteDialogBinding, presenting: pendingDeletion, actions: deleteActions, message: deleteMessage)
        #else
        .alert(L("删除模型文件？"), isPresented: deleteDialogBinding, presenting: pendingDeletion, actions: deleteActions, message: deleteMessage)
        #endif
        .task {
            await tinyASR.refresh()
            await modelManager.refreshAll()
        }
    }

    private var deleteDialogBinding: Binding<Bool> {
        Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } })
    }

    @ViewBuilder
    private func deleteActions(target: DeletionTarget) -> some View {
        Button(L("删除"), role: .destructive) {
            switch target {
            case .whisper(let model):
                let id = model.id
                Task { await modelManager.delete(modelID: id) }
            case .tinyASR(let pack):
                Task { await tinyASR.remove(pack) }
            }
        }
        Button(L("取消"), role: .cancel) {}
    }

    private func deleteMessage(target: DeletionTarget) -> some View {
        switch target {
        case .whisper(let model):
            let mb = Double(modelManager.diskUsage[model.id] ?? 0) / 1_000_000.0
            return Text(String(format: L("删除“%@”可释放约 %.0f MB 空间。再次使用此模型时需要重新下载。"), locale: .current, model.name, mb))
        case .tinyASR(let pack):
            return Text(pack.languageNames)
        }
    }
}

private struct ModelRow: View {
    let title: String
    let status: ResourceStatus
    let error: String?
    let busy: Bool
    var model: WhisperModelDescriptor? = nil
    var directory: URL? = nil
    var usage: Int64 = 0
    let requestDelete: () -> Void
    #if os(macOS)
    private let installedHelp = L("已安装，右键可删除")
    #else
    private let installedHelp = L("已安装，长按可删除")
    #endif

    private var canDelete: Bool {
        switch status {
        case .ready: true
        case .download: usage > 0
        case .progress: false
        }
    }

    private var size: String? {
        switch status {
        case .ready where usage > 0: String(format: L("已占 %.0f MB"), locale: .current, Double(usage) / 1_000_000)
        case .download(let size, _, _, _): size
        default: nil
        }
    }

    var body: some View {
        let description = model.map { $0.isBaseline ? "\($0.description) · \(L("默认推荐"))" : $0.description }
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    #if os(iOS)
                    if let description, let size {
                        ViewThatFits(in: .horizontal) {
                            Text(verbatim: "\(description) · \(size)")
                            Text(verbatim: "\(description)\n\(size)")
                        }
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    } else if let detail = description ?? size {
                        Text(detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    #else
                    if let description { Text(description).font(.caption).foregroundStyle(.secondary) }
                    #endif
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                #if os(macOS)
                if let size { Text(size).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                #endif
                switch status {
                case .ready:
                    StatusSignal(kind: .ready, accessibilityLabel: L("已安装"), help: installedHelp)
                        .frame(width: DownloadButton.size)
                case .download(_, let retry, let disabled, let action):
                    DownloadButton(title: title, retry: retry, action: action).disabled(disabled)
                case .progress:
                    status.font(.caption)
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            if model?.exceedsRecommendedDeviceMemory == true {
                Label(L("当前设备内存较小，加载此模型可能闪退，建议使用 Small 或 Base。"), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .contextMenu {
            if canDelete {
                #if os(macOS)
                if let directory {
                    Button(L("在访达中显示"), systemImage: "folder") { NSWorkspace.shared.open(directory) }
                }
                #endif
                Button(L("删除模型文件"), systemImage: "trash", role: .destructive, action: requestDelete).disabled(busy)
            }
        }
    }
}
