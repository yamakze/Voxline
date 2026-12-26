import SwiftUI
import UniformTypeIdentifiers
import VoxlineCore
import VoxlineWorkflow
#if os(macOS)
import AppKit
#endif

public struct TaskSyncSettingsView: View {
    @State private var settings = TaskSyncCoordinator.shared
    @State private var isSelectingFolder = false
    @State private var pendingFolderURL: URL?
    @State private var pendingSummary: TaskSyncCoordinator.MigrationSummary?
    @State private var showMigrationSheet = false
    @State private var showDisableConfirmation = false
    @State private var syncOriginalsInMigration = false
    @State private var isProcessing = false
    @State private var localError: String?
    @State private var containerFolder: URL?

    public init() {}

    private var syncCounts: (tasks: Int, media: Int, uploads: Int, downloads: Int, pending: Int, cloud: Int, conflicts: Int) {
        settings.fileStates.reduce(into: (0, 0, 0, 0, 0, 0, 0)) { counts, file in
            if file.key.pathExtension == "voxline" { counts.0 += 1 } else { counts.1 += 1 }
            switch file.value {
            case .uploading: counts.2 += 1
            case .downloading: counts.3 += 1
            case .waitingForUpload: counts.4 += 1
            case .notDownloaded: counts.5 += 1
            case .conflict: counts.6 += 1
            default: break
            }
        }
    }

    @ViewBuilder private var syncDetails: some View {
        let counts = syncCounts
        if counts.pending > 0 { LabeledContent(L("等待上传"), value: counts.pending.formatted()) }
        if counts.cloud > 0 { LabeledContent(L("仅云端"), value: counts.cloud.formatted()) }
        if counts.conflicts > 0 { LabeledContent(L("版本冲突"), value: counts.conflicts.formatted()).foregroundStyle(.orange) }
        let failures = settings.fileStates.compactMap { url, state -> String? in
            if case .failed(let message) = state { return url.lastPathComponent + " — " + message }
            return nil
        }
        let issues = failures + settings.originalFailures + settings.recoveryWarnings
        if !issues.isEmpty {
            DisclosureGroup(L("需要处理 \(issues.count) 项")) {
                ForEach(issues.indices, id: \.self) { Text(issues[$0]).font(.caption).textSelection(.enabled) }
            }
        }
        if !settings.missingOriginals.isEmpty {
            DisclosureGroup(L("本机未关联的原媒体")) {
                ForEach(settings.missingOriginals.indices, id: \.self) { Text(settings.missingOriginals[$0]).font(.caption) }
            }
        }
        Button(L("立即同步"), systemImage: "arrow.triangle.2.circlepath") {
            runAction { try await settings.retryPublicationAsync() }
        }
        .disabled(settings.isChanging || isProcessing)
    }

    private var glossaryToggle: some View {
        VStack(alignment: .leading, spacing: 6) {
            let store = CommonGlossaryStore.shared.sync
            Toggle(L("同步常用术语"), isOn: Binding(get: { store.enabled }, set: { store.setEnabled($0) }))
                .disabled(settings.isChanging || isProcessing)
            Text(L("按目标语言合并本机和共享词表，已创建任务的术语保持不变。关闭后保留已有词表。"))
                .font(.caption).foregroundStyle(.secondary)
            if let error = store.errorMessage { Text(error).font(.caption).foregroundStyle(.red) }
            Divider()
            let style = PreferenceSync.proofreading
            Toggle(L("同步校对外观"), isOn: Binding(get: { style.enabled }, set: { style.setEnabled($0) }))
                .disabled(settings.isChanging || isProcessing)
            Text(L("同步字幕字体、译文颜色、播放器字幕背景和行距。首次开启时优先使用云端设置。"))
                .font(.caption).foregroundStyle(.secondary)
            if let error = style.errorMessage { Text(error).font(.caption).foregroundStyle(.red) }
        }
    }

    @ViewBuilder private var automaticFolder: some View {
        if let containerFolder {
            Button(L("使用 iCloud Drive 中的 Voxline 文件夹")) { prepareMigration(for: containerFolder) }
                .disabled(settings.isChanging || isProcessing)
        }
    }

    private var copyProgress: some View {
        HStack {
            ProgressView(value: settings.originalProgress).frame(maxWidth: 120)
            Text(L("正在同步原媒体文件…")).font(.caption)
            Button(L("取消")) { settings.cancelOriginalMediaUpload() }.controlSize(.small)
        }
    }

    private var originalMediaToggleBinding: Binding<Bool> {
        Binding(get: { settings.syncOriginalMedia }, set: { enabled in runAction { try await settings.setOriginalMediaSync(enabled) } })
    }

    public var body: some View {
        Group {
            #if os(iOS)
            mobileSettings
            #else
            desktopSettings
            #endif
        }
        .task {
            containerFolder = await Task.detached(priority: .utility) {
                FileManager.default.url(forUbiquityContainerIdentifier: nil)?
                    .appendingPathComponent("Documents/Voxline", isDirectory: true)
            }.value
        }
        .fileImporter(isPresented: $isSelectingFolder, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            switch result {
            case .failure(let error): localError = error.localizedDescription
            case .success(let urls): if let folder = urls.first { prepareMigration(for: folder) }
            }
        }
        .sheet(isPresented: $showMigrationSheet) {
            if let folder = pendingFolderURL, let summary = pendingSummary {
                migrationConfirmationSheet(folder: folder, summary: summary)
            }
        }
        .confirmationDialog(L("关闭 iCloud 同步？"), isPresented: $showDisableConfirmation, titleVisibility: .visible) {
            Button(L("关闭 iCloud 同步"), role: .destructive) { runAction { try await settings.disableAsync(keepingUnavailableInCloud: !settings.skippedTasks.isEmpty) } }
            Button(L("取消"), role: .cancel) {}
        } message: {
            if settings.skippedTasks.isEmpty {
                Text(L("关闭后任务将仅保存在本机，云端现有文件不会被删除。"))
            } else {
                Text(L("以下任务无法复制到本机，原文件将留在原位置。仍要关闭同步吗？") + "\n" + settings.skippedTasks.joined(separator: "\n"))
            }
        }
        .errorAlert(L("任务同步失败"), message: $localError)
    }

    #if os(macOS)
    private var desktopSettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !settings.isEnabled {
                    ContentUnavailableView {
                        Label(L("未启用 iCloud 同步"), systemImage: "icloud.slash")
                    } description: {
                        Text(L("通过 iCloud Drive 目录跨设备同步您的任务项目与字幕成果。"))
                    } actions: {
                        automaticFolder
                        Button { isSelectingFolder = true } label: { Label(L("选择同步文件夹…"), systemImage: "folder.badge.plus") }
                            .buttonStyle(.borderedProminent).controlSize(.small).disabled(settings.isChanging || isProcessing)
                    }
                    .padding(.vertical, 60).frame(maxWidth: .infinity)
                } else {
                    Text(L("同步状态与目录")).font(.headline).foregroundStyle(.secondary)
                    folderLocationCard
                    Text(L("媒体同步策略")).font(.headline).foregroundStyle(.secondary)
                    mediaSyncPolicyCard
                    glossaryToggle.padding(14).settingsGroup()
                    Text(L("实时同步状态与统计")).font(.headline).foregroundStyle(.secondary)
                    liveMonitorCard
                    HStack {
                        Spacer()
                        Button(L("关闭 iCloud 同步"), role: .destructive) { showDisableConfirmation = true }
                            .buttonStyle(.bordered).disabled(settings.isChanging || isProcessing)
                    }
                    .padding(.top, 6)
                }
                if let error = settings.errorMessage {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red).font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("同步异常")).font(.subheadline.bold()).foregroundStyle(.red)
                            Text(error).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Spacer()
                        if settings.isEnabled || settings.needsReconnect {
                            Button(L("重试同步")) { runAction { try await settings.retryPublicationAsync() } }
                                .buttonStyle(.bordered).controlSize(.small).disabled(isProcessing || settings.isChanging)
                        }
                    }
                    .padding(14).background(Color.red.opacity(0.08), in: .rect(cornerRadius: 12))
                }
            }
            .frame(maxWidth: SettingsWidth.form).padding(24).frame(maxWidth: .infinity)
        }
    }

    private var folderLocationCard: some View {
        Group {
            if let folder = settings.folderURL {
                HStack(alignment: .center, spacing: 14) {
                    IconBadge(systemName: "folder.fill", tint: .blue)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(folder.lastPathComponent).font(.system(size: 15, weight: .semibold))
                            HStack(spacing: 4) {
                                Circle().fill(.green).frame(width: 6, height: 6)
                                Text(L("已启用")).font(.caption2.weight(.semibold)).foregroundStyle(.green)
                            }
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Color.green.opacity(0.12), in: .capsule)
                        }
                        Text(folder.path).font(.caption.monospaced()).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                    Spacer()
                    Button(L("在访达中显示")) { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                        .buttonStyle(.bordered).controlSize(.small)
                    Button(L("更换文件夹…")) { isSelectingFolder = true }
                        .buttonStyle(.bordered).controlSize(.small)
                        .disabled(settings.isChanging || settings.isCopyingOriginalMedia || isProcessing)
                }
                .padding(14).settingsGroup()
            }
        }
    }

    private var mediaSyncPolicyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L("同步原音视频媒体文件")).font(.subheadline.weight(.medium))
                    Text(settings.syncOriginalMedia
                         ? L("完整镜像模式：音视频文件将同步至云端，供其他设备直接播放，消耗较多云盘空间。")
                         : L("节省空间模式：仅同步任务配置与字幕文字，原始音视频保留在本地。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: originalMediaToggleBinding).labelsHidden().toggleStyle(.switch)
                    .disabled(settings.isChanging || settings.isCopyingOriginalMedia || isProcessing)
            }
            if settings.isCopyingOriginalMedia {
                copyProgress
            } else if settings.syncOriginalMedia {
                HStack {
                    Spacer()
                    Button(L("重试原媒体上传"), systemImage: "arrow.clockwise") { runAction { try await settings.retryOriginalMediaUpload() } }
                        .buttonStyle(.bordered).controlSize(.small)
                        .disabled(settings.isChanging || settings.isCopyingOriginalMedia || isProcessing)
                }
                .padding(.top, 2)
            }
        }
        .padding(14).settingsGroup()
    }

    private var liveMonitorCard: some View {
        let counts = syncCounts
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 20) {
                metricItem(icon: "doc.text.fill", color: .blue, label: L("任务文档"), value: counts.tasks)
                Divider().frame(height: 14)
                metricItem(icon: "film.fill", color: .purple, label: L("原媒体文件"), value: counts.media)
                Divider().frame(height: 14)
                metricItem(icon: "arrow.up.arrow.down",
                           color: counts.uploads + counts.downloads > 0 ? Color.voxlineAccent : .secondary,
                           label: L("传输中"), value: counts.uploads + counts.downloads)
                Spacer()
            }
            .font(.callout)
            syncDetails
        }
        .padding(14).settingsGroup()
    }

    private func metricItem(icon: String, color: Color, label: String, value: Int) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon).foregroundStyle(color).font(.callout)
            Text(label).foregroundStyle(.secondary)
            Text("\(value)").font(.callout.weight(.semibold).monospacedDigit())
        }
    }
    #endif

    #if os(iOS)
    private var mobileSettings: some View {
        let counts = syncCounts
        return Form {
            if settings.isEnabled {
                Section(L("目标同步文件夹")) {
                    if let folder = settings.folderURL {
                        HStack(spacing: 12) {
                            Label(folder.lastPathComponent, systemImage: "folder").lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                            StatusSignal(kind: .ready).accessibilityLabel(L("已启用")).fixedSize()
                        }
                    }
                    Button(L("更换文件夹…")) { isSelectingFolder = true }
                        .disabled(settings.isChanging || settings.isCopyingOriginalMedia || isProcessing)
                }
                Section {
                    Toggle(L("同步原音视频媒体文件"), isOn: originalMediaToggleBinding)
                        .disabled(settings.isChanging || settings.isCopyingOriginalMedia || isProcessing)
                    if settings.isCopyingOriginalMedia {
                        copyProgress
                    } else if settings.syncOriginalMedia {
                        Button(L("重试原媒体上传"), systemImage: "arrow.clockwise") { runAction { try await settings.retryOriginalMediaUpload() } }
                            .disabled(settings.isChanging || isProcessing)
                    }
                } footer: { Text(L("任务与字幕自动同步，音视频文件可选。")) }
                Section { glossaryToggle }
                Section(L("同步状态")) {
                    LabeledContent(L("任务文档"), value: counts.tasks.formatted())
                    LabeledContent(L("原媒体文件"), value: counts.media.formatted())
                    if counts.uploads > 0 { LabeledContent(L("上传中"), value: counts.uploads.formatted()) }
                    if counts.downloads > 0 { LabeledContent(L("下载中"), value: counts.downloads.formatted()) }
                    syncDetails
                }
                Section {
                    Button(L("关闭 iCloud 同步"), role: .destructive) { showDisableConfirmation = true }
                        .disabled(settings.isChanging || isProcessing)
                }
            } else {
                Section {
                    Label(L("未启用 iCloud 同步"), systemImage: "icloud.slash").foregroundStyle(.secondary)
                    automaticFolder
                    Button(L("选择同步文件夹…"), systemImage: "folder.badge.plus") { isSelectingFolder = true }
                        .disabled(settings.isChanging || isProcessing)
                } footer: { Text(L("通过 iCloud Drive 目录跨设备同步您的任务项目与字幕成果。")) }
            }
            if let error = settings.errorMessage {
                Section(L("同步异常")) {
                    Text(error).font(.subheadline).textSelection(.enabled)
                    if settings.isEnabled || settings.needsReconnect {
                        Button(L("重试同步"), systemImage: "arrow.clockwise") { runAction { try await settings.retryPublicationAsync() } }
                            .disabled(settings.isChanging || isProcessing)
                    }
                }
            }
        }
        .navigationTitle(L("iCloud 同步"))
        .navigationBarTitleDisplayMode(.inline)
    }
    #endif

    private func migrationConfirmationSheet(folder: URL, summary: TaskSyncCoordinator.MigrationSummary) -> some View {
        let cancelMigration = { showMigrationSheet = false; pendingFolderURL = nil; pendingSummary = nil }
        return ModalSheetScaffold(title: L("启用 iCloud 文件夹同步"), icon: "icloud", width: 460, minHeight: 380) {
            Form {
                Section(L("目标同步文件夹")) {
                    Label(folder.lastPathComponent, systemImage: "folder.fill").font(.headline)
                    Text(folder.path).font(.caption).foregroundStyle(.secondary)
                }
                Section(L("本地成果迁移")) {
                    LabeledContent(L("任务文档数")) { Text(L("\(summary.taskCount) 个")).bold() }
                    LabeledContent(L("关联原媒体文件")) {
                        Text(L("\(summary.mediaCount) 个 (\(ByteCountFormatter.string(fromByteCount: summary.mediaBytes, countStyle: .file)))")).bold()
                    }
                }
                if !settings.skippedTasks.isEmpty {
                    Section(L("以下任务将留在原位置")) {
                        ForEach(settings.skippedTasks, id: \.self) { Text($0).font(.caption) }
                    }
                }
                if settings.isCopyingOriginalMedia { copyProgress }
                if let localError { Text(localError).foregroundStyle(.red) }
                Section(L("原媒体同步选项")) {
                    Toggle(L("同时复制并同步原音视频文件"), isOn: $syncOriginalsInMigration)
                    Text(L("同时将源音视频上传至云端供其他设备直接下载（需要较多存储与网络带宽）。")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        } footerLeading: {
            #if os(iOS)
            Button(L("取消"), action: cancelMigration).disabled(isProcessing)
            #endif
        } footerTrailing: {
            #if os(macOS)
            Button(L("取消"), action: cancelMigration).keyboardShortcut(.cancelAction).disabled(isProcessing)
            #endif
            Button(L("迁移并启用")) {
                runAction {
                    try await settings.enable(folder: folder, originals: syncOriginalsInMigration)
                    cancelMigration()
                }
            }
            .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(isProcessing)
        }
        .interactiveDismissDisabled(isProcessing)
    }

    private func prepareMigration(for folder: URL) {
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        do {
            pendingSummary = try settings.migrationSummary()
            pendingFolderURL = folder
            localError = nil
            syncOriginalsInMigration = settings.syncOriginalMedia
            showMigrationSheet = true
        } catch {
            localError = L("迁移检查失败：\(error.localizedDescription)")
        }
    }

    private func runAction(_ work: @escaping @MainActor () async throws -> Void) {
        isProcessing = true
        localError = nil
        Task {
            defer { isProcessing = false }
            do { try await work() }
            catch is CancellationError { /* User cancelled the original media copy. */ }
            catch { localError = error.localizedDescription }
        }
    }
}
