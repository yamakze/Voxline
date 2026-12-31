import SwiftUI
import VoxlineTinyASR

struct TinyASRPackRow: View {
    let pack: TinyASRPack
    var manager: TinyASRModelManager = .shared
    var onRequestDelete: (() -> Void)? = nil

    var body: some View {
        let name = pack.languages.map(LanguagePicker.name).joined(separator: " / ")
        VStack(alignment: .leading) {
            HStack(spacing: 8) {
                Text(name).frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    if manager.installed.contains(pack.id) {
                        if let onRequestDelete {
                            Button(L("删除"), role: .destructive, action: onRequestDelete)
                                .disabled(manager.downloading != nil)
                        } else {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                .accessibilityLabel(L("已安装"))
                        }
                    } else if manager.downloading == pack.id {
                        ProgressView().controlSize(.small)
                        Button(L("取消")) { manager.cancel() }
                    } else {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(pack.bytes), countStyle: .file))
                            .font(.caption).foregroundStyle(.secondary)
                        Button(L("下载")) { manager.install(pack) }.disabled(manager.downloading != nil)
                    }
                }
                .fixedSize()
            }
            .buttonStyle(.borderless)
            if let failure = manager.packFailure, failure.id == pack.id {
                Text(failure.message).font(.caption).foregroundStyle(.red)
            }
        }
    }
}
