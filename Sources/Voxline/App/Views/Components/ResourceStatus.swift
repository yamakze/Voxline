import SwiftUI

struct DownloadButton: View {
    let title: String
    var cloud = false
    var retry = false
    let action: () -> Void

    #if os(macOS)
    static let size: CGFloat = 28
    #else
    static let size: CGFloat = 44
    #endif

    var body: some View {
        let label = retry ? L("重新下载") : cloud ? L("从云端下载") : L("下载")
        Button(action: action) {
            Image(systemName: retry ? "arrow.clockwise.circle" : cloud ? "icloud.and.arrow.down" : "arrow.down.circle")
                .font(.title2).frame(minWidth: Self.size, minHeight: Self.size).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).help(label).accessibilityLabel(label).accessibilityValue(title)
    }
}

struct TransferProgress<Detail: View>: View {
    let fraction: Double?
    var cancel: (() -> Void)? = nil
    @ViewBuilder let detail: Detail

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if fraction == nil { ProgressView().controlSize(.small) }
                detail
                Spacer(minLength: 4)
                if let fraction { Text(fraction, format: .percent.precision(.fractionLength(0))) }
                if let cancel { Button(L("取消"), action: cancel).controlSize(.small).buttonStyle(.borderless) }
            }
            .font(.caption.monospacedDigit())
            if let fraction { ProgressView(value: fraction) }
        }
    }
}

enum ResourceStatus: View {
    case ready
    case download(size: String? = nil, retry: Bool = false, disabled: Bool = false, action: () -> Void)
    case progress(String, cancel: (() -> Void)? = nil)

    var body: some View {
        HStack(spacing: 8) {
            switch self {
            case .ready:
                Label(StatusSignalKind.ready.defaultLabel, systemImage: "checkmark")
                    .labelStyle(.titleAndIcon).foregroundStyle(StatusSignalKind.ready.tintColor)
            case .download(let size, let retry, let disabled, let action):
                if let size { Text(size).font(.caption).monospacedDigit().foregroundStyle(.secondary) }
                Button(retry ? L("重新下载") : L("下载"), action: action).foregroundStyle(.tint).disabled(disabled)
            case .progress(let text, let cancel):
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(text).monospacedDigit().foregroundStyle(.secondary)
                if let cancel {
                    Button(action: cancel) {
                        Image(systemName: "xmark.circle").font(.title3)
                            .frame(minWidth: DownloadButton.size, minHeight: DownloadButton.size).contentShape(Rectangle())
                    }
                    .accessibilityLabel(L("取消")).help(L("取消"))
                }
            }
        }
        .buttonStyle(.borderless)
        .fixedSize(horizontal: false, vertical: true)
    }
}
