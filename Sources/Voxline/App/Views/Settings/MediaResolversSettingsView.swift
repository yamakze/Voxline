import SwiftUI
import UniformTypeIdentifiers
import VoxlineMedia
#if os(macOS)
import AppKit
#else
import UIKit
#endif

public struct MediaResolversSettingsView: View {
    @State private var store = MediaResolverStore.shared
    @State private var showFileImporter = false
    @State private var showURLImporter = false
    @State private var remoteScriptURLText = ""
    @State private var isImportingURL = false
    @State private var editingResolver: InstalledMediaResolver?
    @State private var pendingImport: MediaResolverStore.ScriptImport?
    @State private var deletingResolver: InstalledMediaResolver?
    @State private var errorMessage: String?
    @State private var statusBanner: String?

    @State private var testURLText = ""
    @State private var testResolverID: String?
    @State private var isTesting = false
    @State private var testResultSummary: String?
    @State private var testTask: Task<Void, Never>?

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            HStack {
                Text(L("媒体解析器")).font(.headline)
                Spacer()
                importButtons
            }
            .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 10)
            Divider()
            #endif

            if let banner = statusBanner {
                InlineBanner(banner, tone: .info, icon: "checkmark.circle")
                    .padding(.horizontal, 16).padding(.top, 10)
            }
            if let error = errorMessage ?? store.errorMessage {
                InlineBanner(error, tone: .error, icon: "exclamationmark.triangle")
                    .padding(.horizontal, 16).padding(.top, 10)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(store.resolvers) { resolver in
                        resolverRow(resolver)
                    }
                    testResolverCard
                }
                .padding(16)
            }
        }
        #if os(iOS)
        .navigationTitle(L("媒体解析器"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button { showFileImporter = true } label: { Label(L("从文件导入脚本…"), systemImage: "doc.badge.plus") }
                    Button { showURLImporter = true } label: { Label(L("从链接导入脚本…"), systemImage: "link.badge.plus") }
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        #endif
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.javaScript, .plainText], allowsMultipleSelection: false) { result in
            switch result {
            case .failure(let error):
                errorMessage = error.localizedDescription
            case .success(let urls):
                guard let url = urls.first else { return }
                Task {
                    do { pendingImport = try await store.inspectImport(from: url) }
                    catch { errorMessage = error.localizedDescription }
                }
            }
        }
        .task { await store.load() }
        .alert(L("安装解析器？"), isPresented: Binding(get: { pendingImport != nil }, set: { if !$0 { pendingImport = nil } }),
               presenting: pendingImport) { pending in
            Button(L("安装")) {
                Task {
                    do {
                        try await store.install(pending)
                        errorMessage = nil
                        statusBanner = L("已导入解析器：\(pending.manifest.name) (\(pending.manifest.version))")
                    } catch { errorMessage = error.localizedDescription }
                }
            }
            Button(L("取消"), role: .cancel) {}
        } message: { pending in
            let name = "\(pending.manifest.name) \(pending.manifest.version) (\(pending.id))"
            if let old = pending.replacing {
                Text(L("将用 \(name) 替换 \(old.manifest.name)。新脚本不会继承旧配置或凭据。"))
            } else { Text(name) }
        }
        .sheet(isPresented: $showURLImporter) { importURLSheet }
        .sheet(item: $editingResolver) { resolver in
            MediaResolverConfigSheet(resolver: resolver, store: store) {
                statusBanner = L("已保存“\(resolver.manifest.name)”配置。")
            }
        }
        .confirmationDialog(
            deletingResolver?.origin == .override ? L("恢复内置解析器？") : L("删除自定义解析器？"),
            isPresented: Binding(get: { deletingResolver != nil }, set: { if !$0 { deletingResolver = nil } }),
            titleVisibility: .visible
        ) {
            Button(deletingResolver?.origin == .override ? L("移除覆盖并恢复内置") : L("删除解析器"), role: .destructive) {
                guard let target = deletingResolver else { return }
                Task {
                    do {
                        try await store.removeCustom(id: target.id)
                        deletingResolver = nil
                        errorMessage = nil
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
            Button(L("取消"), role: .cancel) { deletingResolver = nil }
        } message: {
            Text(deletingResolver?.origin == .override
                 ? L("将删除本地覆盖脚本并恢复 App 内置版本。")
                 : L("将从本设备删除该脚本及其配置与钥匙串凭据。"))
        }
        .onDisappear { testTask?.cancel() }
    }

    private var importButtons: some View {
        HStack(spacing: 8) {
            Button { showFileImporter = true } label: { Label(L("导入脚本…"), systemImage: "doc.badge.plus") }
                .buttonStyle(.bordered).controlSize(.small)
            Button { showURLImporter = true } label: { Label(L("从链接导入…"), systemImage: "link.badge.plus") }
                .buttonStyle(.borderedProminent).controlSize(.small)
        }
    }

    private func resolverRow(_ resolver: InstalledMediaResolver) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                IconBadge(
                    systemName: resolver.origin == .direct ? "globe" : "puzzlepiece.extension",
                    tint: resolver.isEnabled ? (resolver.origin == .direct ? .blue : .indigo) : .secondary,
                    size: 36, cornerRadius: 8
                )
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(resolver.manifest.name).font(.subheadline.weight(.semibold))
                        Text("v\(resolver.manifest.version)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                        badge(for: resolver)
                    }
                    if let summary = resolver.manifest.summary {
                        Text(summary).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(resolver.manifest.hosts.joined(separator: ", "))
                        .font(.caption2.monospaced()).foregroundStyle(.tertiary).lineLimit(1)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { resolver.isEnabled },
                    set: { enabled in
                        do { try store.setEnabled(enabled, id: resolver.id) }
                        catch { errorMessage = error.localizedDescription }
                    }
                ))
                .labelsHidden()
            }

            HStack(spacing: 8) {
                if !resolver.manifest.settings.isEmpty {
                    Button(L("配置")) { editingResolver = resolver }
                        .buttonStyle(.bordered).controlSize(.small)
                }
                if let script = resolver.script {
                    Button(L("复制脚本")) {
                        copyToPasteboard(script)
                        statusBanner = L("已复制“\(resolver.manifest.name)”脚本到剪贴板。")
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                }
                if resolver.origin == .custom || resolver.origin == .override {
                    Button(resolver.origin == .override ? L("恢复内置") : L("删除"), role: .destructive) {
                        deletingResolver = resolver
                    }
                    .buttonStyle(.borderless).foregroundStyle(.red).controlSize(.small)
                }
                Spacer()
                Text(resolver.id).font(.caption2.monospaced()).foregroundStyle(.tertiary)
            }
        }
        .padding(12)
        .background(Color.voxlineControlBackground, in: .rect(cornerRadius: 10))
    }

    private func badge(for resolver: InstalledMediaResolver) -> some View {
        let title: String
        let tint: Color
        if resolver.origin == .override {
            title = L("覆盖内置")
            tint = .orange
        } else if resolver.origin != .custom {
            title = L("内置")
            tint = .secondary
        } else {
            title = L("自定义")
            tint = .teal
        }
        return Text(title)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(tint.opacity(0.14), in: .capsule)
            .foregroundStyle(tint)
    }

    private var testResolverCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("测试解析器")).font(.subheadline.weight(.semibold))
            HStack(spacing: 8) {
                TextField(L("输入媒体链接测试匹配与输出"), text: $testURLText)
                    .textFieldStyle(.roundedBorder)
                Picker(L("解析器"), selection: $testResolverID) {
                    Text(L("自动匹配")).tag(nil as String?)
                    ForEach(store.resolvers.filter(\.isEnabled)) { resolver in
                        Text(resolver.manifest.name).tag(Optional(resolver.id))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 160)
                Button(isTesting ? L("停止") : L("测试")) {
                    if isTesting {
                        testTask?.cancel()
                    } else {
                        runTest()
                    }
                }
                .buttonStyle(.bordered)
                .disabled(testURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isTesting)
            }
            if isTesting {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("正在执行解析…")).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let summary = testResultSummary {
                Text(summary).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(12)
        .background(Color.voxlineControlBackground, in: .rect(cornerRadius: 10))
    }

    private var importURLSheet: some View {
        ModalSheetScaffold(title: L("从链接导入解析器"), icon: "link.badge.plus", width: 460, minHeight: 220, maxHeight: 280) {
            Form {
                Section(L("脚本地址")) {
                    TextField(L("脚本链接"), text: $remoteScriptURLText, prompt: Text("https://.../resolver.js"))
                        #if os(iOS)
                        .keyboardType(.URL).textInputAutocapitalization(.never)
                        #endif
                    Text(L("仅导入可信来源的单文件 JS 解析器脚本。")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        } footerLeading: {
            Button(L("取消")) { showURLImporter = false }.disabled(isImportingURL)
        } footerTrailing: {
            Button(isImportingURL ? L("导入中…") : L("导入")) {
                guard let url = URL(string: remoteScriptURLText.trimmingCharacters(in: .whitespacesAndNewlines)),
                      ["https", "http"].contains(url.scheme?.lowercased()) else {
                    errorMessage = MediaResolverError.invalidURL.localizedDescription
                    return
                }
                isImportingURL = true
                Task {
                    defer { isImportingURL = false }
                    do {
                        let pending = try await store.inspectImport(from: url)
                        errorMessage = nil
                        remoteScriptURLText = ""
                        showURLImporter = false
                        pendingImport = pending
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isImportingURL || remoteScriptURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func runTest() {
        guard let url = URL(string: testURLText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            errorMessage = MediaResolverError.invalidURL.localizedDescription
            return
        }
        errorMessage = nil
        testResultSummary = nil
        isTesting = true
        testTask = Task {
            defer { isTesting = false; testTask = nil }
            do {
                let result = try await store.resolve(url: url, preferAudioOnly: false, resolverID: testResolverID)
                let lines = result.items.prefix(5).map { item in
                    let formats = item.streams.map { "\($0.label) (\($0.format.rawValue))" }.joined(separator: ", ")
                    return "• \(item.title) [\(formats)]"
                }
                testResultSummary = L("\(result.resolverName) → \(result.items.count) 项") + "\n" + lines.joined(separator: "\n")
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func copyToPasteboard(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}

private struct MediaResolverConfigSheet: View {
    let resolver: InstalledMediaResolver
    let store: MediaResolverStore
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var values: [String: String] = [:]
    @State private var isLoading = true
    @State private var isSaving = false
    @State private var errorMessage: String?

    var body: some View {
        ModalSheetScaffold(
            title: L("配置：\(resolver.manifest.name)"),
            icon: "slider.horizontal.3", width: 460, minHeight: 280, maxHeight: 440
        ) {
            VStack(spacing: 0) {
                if let errorMessage {
                    InlineBanner(errorMessage, tone: .error, icon: "exclamationmark.triangle")
                        .padding(.horizontal, 16).padding(.top, 8)
                }
                if isLoading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Form {
                        Section(L("参数设置")) {
                            ForEach(resolver.manifest.settings) { field in
                                let binding = Binding<String>(
                                    get: { values[field.key] ?? "" },
                                    set: { values[field.key] = $0 }
                                )
                                if field.secret {
                                    SecureField(field.label, text: binding, prompt: Text(field.placeholder ?? ""))
                                } else {
                                    TextField(field.label, text: binding, prompt: Text(field.placeholder ?? ""))
                                        #if os(iOS)
                                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                                        #endif
                                }
                            }
                        }
                    }
                    .formStyle(.grouped)
                }
            }
        } footerLeading: {
            Button(L("取消")) { dismiss() }.disabled(isSaving)
        } footerTrailing: {
            Button(L("保存")) { save() }
                .buttonStyle(.borderedProminent).disabled(isLoading || isSaving)
        }
        .task {
            do {
                values = try await store.settingsValues(for: resolver.id)
                isLoading = false
            } catch {
                errorMessage = error.localizedDescription
                isLoading = false
            }
        }
    }

    private func save() {
        isSaving = true
        errorMessage = nil
        Task {
            defer { isSaving = false }
            do {
                try await store.saveSettings(values, for: resolver.id)
                onSaved()
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
