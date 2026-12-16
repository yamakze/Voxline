import SwiftUI
import VoxlineCore
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

private struct AppIconView: View {
    var size: CGFloat = 40

    var body: some View {
        #if os(macOS)
        if let icon = NSApp?.applicationIconImage {
            Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 3, y: 1.5)
        } else { fallbackIcon }
        #elseif os(iOS)
        if let uiImage = Self.cachedIOSAppIcon {
            Image(uiImage: uiImage).resizable().aspectRatio(contentMode: .fit)
                .frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: size * 0.22))
        } else { fallbackIcon }
        #else
        fallbackIcon
        #endif
    }

    #if os(iOS)
    private static let cachedIOSAppIcon: UIImage? = {
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            if let icons = Bundle.main.infoDictionary?[key] as? [String: Any],
               let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
               let files = primary["CFBundleIconFiles"] as? [String],
               let last = files.last, let image = UIImage(named: last) { return image }
        }
        for name in ["AppIcon60x60", "AppIcon76x76", "AppIcon"] {
            if let image = UIImage(named: name) { return image }
        }
        return (Bundle.main.path(forResource: "AppIcon60x60@2x", ofType: "png")
                ?? Bundle.main.path(forResource: "AppIcon76x76@2x~ipad", ofType: "png"))
            .flatMap(UIImage.init(contentsOfFile:))
    }()
    #endif

    private var fallbackIcon: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.22).fill(Color.voxlineAccent.gradient)
            Image(systemName: "arrow.clockwise").font(.system(size: size * 0.46, weight: .semibold)).foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }
}

#if os(macOS)
public struct MacCheckForUpdatesButton: View {
    private var updater = MacUpdater.shared
    public init() {}
    public var body: some View {
        Button(L("检查更新…")) { updater.checkForUpdates() }
            .disabled(!updater.canCheckForUpdates).accessibilityLabel(L("检查更新"))
    }
}
#endif

public struct AppUpdatesSettingsView: View {
    public init() {}
    public var body: some View {
        #if os(macOS)
        MacAppUpdatesSettingsView()
        #elseif os(iOS)
        IOSAppUpdatesSettingsView()
        #else
        EmptyView()
        #endif
    }
}

#if os(macOS)
private struct MacAppUpdatesSettingsView: View {
    private var updater = MacUpdater.shared

    private var versionText: String {
        let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
            return String(format: L("版本 %@ (%@)"), ver, build)
        }
        return String(format: L("版本 %@"), ver)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center, spacing: 14) {
                    AppIconView(size: 42)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Voxline").font(.headline)
                        Text(versionText).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { updater.checkForUpdates() } label: { Label(L("检查更新…"), systemImage: "arrow.clockwise") }
                        .buttonStyle(.bordered).disabled(!updater.canCheckForUpdates).accessibilityLabel(L("检查更新"))
                }
                .padding(16).nativeControlSurface(cornerRadius: 14)

                VStack(alignment: .leading, spacing: 14) {
                    Text(L("更新选项")).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    Toggle(L("自动检查更新"), isOn: Binding(get: { updater.automaticallyChecksForUpdates }, set: { updater.setAutomaticChecking($0) }))
                        .disabled(!updater.isConfigured).accessibilityLabel(L("自动检查更新"))
                    Divider()
                    Toggle(L("自动下载更新"), isOn: Binding(get: { updater.automaticallyDownloadsUpdates }, set: { updater.setAutomaticDownloads($0) }))
                        .disabled(!updater.isConfigured || !updater.automaticallyChecksForUpdates).accessibilityLabel(L("自动下载更新"))
                    if !updater.isConfigured {
                        Label(L("此版本未配置自动更新通道"), systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(16).nativeControlSurface(cornerRadius: 14)

                if let error = updater.errorMessage {
                    InlineBanner("\(L("更新检查失败"))：\(error)", tone: .warning)
                }
            }
            .frame(maxWidth: 540).padding(24).frame(maxWidth: .infinity, alignment: .top)
        }
    }
}
#endif

#if os(iOS)
private struct IOSAppUpdatesSettingsView: View {
    @State private var session = ReleaseUpdateSession()
    @State private var copiedSourceURL = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                HStack(alignment: .center, spacing: 12) {
                    AppIconView(size: 40)
                    Text("Voxline").font(.headline)
                    Spacer()
                    Text(String(format: L("版本 %@"), session.currentVersion ?? "—")).font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(16).nativeControlSurface(cornerRadius: 14)

                statusCard
                sourceCard
            }
            .padding(.horizontal, 16).padding(.vertical, 20)
        }
        .task { await session.check() }
        .navigationTitle(L("检查更新"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var sourceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("订阅更新源")).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            Text(L("添加 SideStore 或 AltStore 源后，可直接接收并一键覆盖安装新版本。"))
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button { openURL(ReleaseUpdateSession.sideStoreSubscribeURL) } label: {
                    Label("SideStore", systemImage: "plus.app")
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
                Button { openURL(ReleaseUpdateSession.altStoreSubscribeURL) } label: {
                    Label("AltStore", systemImage: "plus.app")
                }
                .buttonStyle(.bordered).controlSize(.small)
                Spacer()
                Button {
                    UIPasteboard.general.string = ReleaseUpdateSession.altStoreSourceURL.absoluteString
                    copiedSourceURL = true
                } label: {
                    Label(copiedSourceURL ? L("已复制") : L("复制源地址"), systemImage: copiedSourceURL ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered).controlSize(.small)
            }
        }
        .padding(16).nativeControlSurface(cornerRadius: 14)
    }

    @ViewBuilder
    private var statusCard: some View {
        switch session.state {
        case .idle: EmptyView()
        case .checking:
            HStack(spacing: 12) { ProgressView().controlSize(.small); Text(L("正在检查更新…")).font(.subheadline).foregroundStyle(.secondary); Spacer() }
                .padding(16).nativeControlSurface(cornerRadius: 14)
        case .upToDate:
            HStack(spacing: 12) { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.title3); Text(L("当前已是最新版本")).font(.subheadline.weight(.medium)); Spacer() }
                .padding(16).nativeControlSurface(cornerRadius: 14)
        case .noRelease:
            VStack(alignment: .leading, spacing: 12) {
                Label(L("暂无可用更新"), systemImage: "info.circle.fill").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button { openURL(session.releasesURL) } label: { Label(L("前往 GitHub"), systemImage: "arrow.up.right.square") }
                        .buttonStyle(.bordered).controlSize(.small)
                }
            }
            .padding(16).nativeControlSurface(cornerRadius: 14)
        case .failed(let error):
            VStack(alignment: .leading, spacing: 10) {
                InlineBanner("\(L("更新检查失败"))：\(error)", tone: .warning)
                HStack {
                    Spacer()
                    Button { Task { await session.check() } } label: { Label(L("重试"), systemImage: "arrow.clockwise") }
                        .buttonStyle(.bordered).controlSize(.small)
                }
            }
        case .available(let release):
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles").foregroundStyle(Color.voxlineAccent).font(.title3)
                    Text(String(format: L("发现新版本：%@"), release.version)).font(.headline)
                    Spacer()
                }
                if let body = release.body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(L("更新内容")).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    ScrollView { Text(.init(body)).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(maxHeight: 220).padding(10).background(Color.primary.opacity(0.04), in: .rect(cornerRadius: 10))
                }
                HStack(spacing: 12) {
                    if let ipaURL = release.ipaURL {
                        Button { openURL(ipaURL) } label: { Label(L("下载 IPA"), systemImage: "arrow.down.circle") }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                    }
                    Button { openURL(release.htmlURL) } label: { Label(L("版本详情"), systemImage: "safari") }
                        .buttonStyle(.bordered).controlSize(.small)
                }
            }
            .padding(16).nativeControlSurface(cornerRadius: 14)
        }
    }
}
#endif
