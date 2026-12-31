import SwiftUI
import VoxlineCore
import VoxlineWhisperKit
import VoxlineTinyASR
#if os(macOS)
import AppKit
#endif

public struct ModelManagementView: View {
    private enum DeletionTarget {
        case whisper(WhisperModelDescriptor)
        case tinyASR(TinyASRPack)
    }

    @State private var modelManager = ModelManager.shared
    @State private var tinyASR = TinyASRModelManager.shared
    @State private var pendingDeletion: DeletionTarget?

    public init() {}

    private var storageSegments: [StorageSegment] {
        let colors: [Color] = [.blue, .teal, .purple, .indigo, .orange]
        var segments: [StorageSegment] = ModelManager.availableModels.enumerated().compactMap { idx, model in
            guard let bytes = modelManager.diskUsage[model.id], bytes > 0 else { return nil }
            return StorageSegment(title: model.name, byteCount: bytes, color: colors[idx % colors.count])
        }
        if tinyASR.bytes > 0 {
            segments.append(StorageSegment(title: "TinyASR", byteCount: tinyASR.bytes, color: .green))
        }
        return segments
    }

    public var body: some View {
        let totalBytes = modelManager.totalDiskUsage() + tinyASR.bytes
        let mb = Double(totalBytes) / 1_000_000.0
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label(L("模型储存空间"), systemImage: "internaldrive").font(.headline)
                        Spacer()
                        Text(mb >= 1000 ? String(format: L("已用 %.2f GB"), locale: .current, mb / 1000.0) : String(format: L("已用 %.0f MB"), locale: .current, mb))
                            .font(.subheadline.monospacedDigit().bold()).foregroundStyle(.secondary)
                    }
                    StorageBreakdownBar(segments: storageSegments) {
                        #if os(macOS)
                        Button {
                            if let dir = modelManager.modelDirectories.values.first?.deletingLastPathComponent() { NSWorkspace.shared.open(dir) }
                        } label: { Label(L("打开目录"), systemImage: "folder") }
                            .buttonStyle(.bordered).controlSize(.small).help(L("在访达中打开模型存储目录"))
                        #endif
                    }
                    if let error = modelManager.storageError ?? tinyASR.storageError { Text(error).foregroundStyle(.red).font(.caption) }
                }
                .padding(16).settingsGroup()

                DisclosureGroup {
                    ForEach(TinyASRPack.all) { pack in
                        TinyASRPackRow(pack: pack, manager: tinyASR, onRequestDelete: { pendingDeletion = .tinyASR(pack) })
                            .padding(.vertical, 4)
                    }
                } label: {
                    Text(verbatim: "TinyASR").font(.headline)
                }
                .padding(16).settingsGroup()

                VStack(alignment: .leading, spacing: 12) {
                    Text(L("可用模型")).font(.headline).foregroundStyle(.secondary)
                    VStack(spacing: 10) {
                        ForEach(ModelManager.availableModels) { model in
                            ModelCardRow(
                                model: model, status: modelManager.status(for: model.id),
                                usage: modelManager.diskUsage[model.id] ?? 0,
                                directory: modelManager.modelDirectories[model.id],
                                isDeleting: modelManager.deletingModels.contains(model.id),
                                isOperating: modelManager.isOperating,
                                deletionError: modelManager.deletionErrors[model.id],
                                onDownload: { modelManager.download(modelID: model.id) },
                                onCancel: { modelManager.cancelDownload(modelID: model.id) },
                                onRequestDelete: { pendingDeletion = .whisper(model) }
                            )
                        }
                    }
                }
            }
            #if os(macOS)
            .frame(maxWidth: SettingsWidth.management).padding(24).frame(maxWidth: .infinity)
            #else
            .padding(24)
            #endif
        }
        #if os(iOS)
        .navigationTitle(L("模型管理"))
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
            return Text(pack.languages.map(LanguagePicker.name).joined(separator: " / "))
        }
    }
}

private struct ModelCardRow: View {
    let model: WhisperModelDescriptor
    let status: ModelStatus
    let usage: Int64
    let directory: URL?
    let isDeleting: Bool
    let isOperating: Bool
    let deletionError: String?
    let onDownload: () -> Void
    let onCancel: () -> Void
    let onRequestDelete: () -> Void

    private var modelError: String? {
        if case .failed(let r) = status { return r }
        if case .corrupted(let r) = status { return r }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 14) {
                IconBadge(systemName: "cpu", tint: model.isBaseline ? .accentColor : .secondary, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(model.name).font(.headline)
                        if model.isBaseline {
                            Text(L("默认推荐")).font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.12), in: .capsule).foregroundStyle(Color.accentColor)
                        }
                    }
                    HStack(spacing: 6) {
                        Text(model.description).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Text("•").font(.caption2).foregroundStyle(.tertiary)
                        Text(usage > 0
                             ? String(format: L("已占 %.0f MB"), locale: .current, Double(usage) / 1_000_000.0)
                             : String(format: L("约 %.0f MB"), locale: .current, model.expectedSizeMB))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 16)
                trailingArea
            }
            .padding(14)

            if case .downloading(let component, let progress) = status {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(String(format: L("正在下载 %@…"), component)).font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                        Text(String(format: "%.0f%%", progress * 100)).font(.caption2.monospacedDigit().weight(.semibold)).foregroundStyle(Color.accentColor)
                    }
                    ProgressView(value: progress, total: 1.0).progressViewStyle(.linear).tint(Color.accentColor)
                }
                .padding(.leading, 54).padding(.trailing, 14).padding(.bottom, 12)
            } else if case .checking = status {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("正在校验模型文件完整性…")).font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.leading, 54).padding(.trailing, 14).padding(.bottom, 12)
            }

            if let error = deletionError {
                HStack(alignment: .top, spacing: 8) {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    Spacer()
                    Button(L("重试删除"), role: .destructive, action: onRequestDelete).buttonStyle(.borderless).disabled(isOperating || isDeleting)
                }
                .padding(.leading, 54).padding(.trailing, 14).padding(.bottom, 12)
            } else if let reason = modelError {
                Text(reason).font(.caption).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 54).padding(.trailing, 14).padding(.bottom, 12)
            }
            if model.exceedsRecommendedDeviceMemory {
                Label(L("当前设备内存较小，加载此模型可能闪退，建议使用 Small 或 Base。"), systemImage: "exclamationmark.triangle")
                    .font(.caption2).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 54).padding(.trailing, 14).padding(.bottom, 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsGroup()
        .hoverSurface(cornerRadius: 12)
        .contextMenu { contextMenuItems }
        #if os(macOS)
        .help(helpText)
        #endif
    }

    #if os(macOS)
    private var helpText: String {
        switch status {
        case .ready: L("右键查看操作选项（在访达中显示、删除模型）")
        case .notDownloaded, .cancelled: L("右键点击可下载模型")
        case .downloading, .checking: L("右键点击可取消下载")
        case .failed, .corrupted: L("右键点击可重新下载或删除")
        case .cancelling: ""
        }
    }
    #endif

    @ViewBuilder
    private var trailingArea: some View {
        if isDeleting {
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text(L("正在删除…")).font(.caption2).foregroundStyle(.secondary) }
        } else {
            switch status {
            case .ready:
                HStack(spacing: 8) {
                    StatusSignal(modelStatus: status)
                    Menu { contextMenuItems } label: { Image(systemName: "ellipsis.circle").foregroundStyle(.secondary) }
                        .menuStyle(.borderlessButton).fixedSize().accessibilityLabel(L("删除模型文件"))
                }
            case .notDownloaded, .cancelled:
                HStack(spacing: 8) {
                    StatusSignal(modelStatus: status)
                    Button(L("下载"), action: onDownload).buttonStyle(.bordered).controlSize(.small).disabled(isOperating || isDeleting)
                }
            case .failed, .corrupted:
                HStack(spacing: 8) {
                    StatusSignal(modelStatus: status)
                    Button(L("重新下载"), action: onDownload).buttonStyle(.bordered).controlSize(.small).disabled(isOperating || isDeleting)
                }
            case .downloading, .checking:
                Button(L("取消"), action: onCancel).buttonStyle(.bordered).controlSize(.small)
            case .cancelling:
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text(L("正在取消…")).font(.caption2).foregroundStyle(.secondary) }
            }
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        switch status {
        case .ready, .failed, .corrupted:
            if case .ready = status {} else {
                Button(action: onDownload) { Label(L("重新下载"), systemImage: "arrow.clockwise") }.disabled(isOperating || isDeleting)
            }
            #if os(macOS)
            if let directory {
                Button { NSWorkspace.shared.open(directory) } label: { Label(L("在访达中显示"), systemImage: "folder") }
                Divider()
            }
            #endif
            Button(action: onRequestDelete) { Label(L("删除模型文件"), systemImage: "trash") }.disabled(isOperating || isDeleting)
        case .notDownloaded, .cancelled:
            Button(action: onDownload) { Label(L("下载模型"), systemImage: "arrow.down.circle") }.disabled(isOperating || isDeleting)
        case .downloading, .checking:
            Button(action: onCancel) { Label(L("取消下载"), systemImage: "xmark.circle") }
        case .cancelling:
            EmptyView()
        }
    }
}
