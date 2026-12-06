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

    public init() {}

    public var body: some View {
        Group {
            #if os(iOS)
            mobileSettings
            #else
            desktopSettings
            #endif
        }
        .fileImporter(
            isPresented: $isSelectingFolder,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .failure(let error):
                localError = error.localizedDescription
            case .success(let urls):
                guard let folder = urls.first else { return }
                prepareMigration(for: folder)
            }
        }
        .sheet(isPresented: $showMigrationSheet) {
            if let folder = pendingFolderURL, let summary = pendingSummary {
                migrationConfirmationSheet(folder: folder, summary: summary)
            }
        }
        .confirmationDialog(
            String(localized: "关闭 iCloud 文件夹同步？", bundle: appLocalizationBundle),
            isPresented: $showDisableConfirmation,
            titleVisibility: .visible
        ) {
            Button(String(localized: "保存本地成果并关闭", bundle: appLocalizationBundle), role: .destructive) {
                disableSync()
            }
            Button(String(localized: "取消", bundle: appLocalizationBundle), role: .cancel) {}
        } message: {
            Text(String(localized: "关闭后任务将仅保存在本机，云端现有文件不会被删除。", bundle: appLocalizationBundle))
        }
        .alert(String(localized: "操作失败", bundle: appLocalizationBundle), isPresented: Binding(
            get: { localError != nil },
            set: { if !$0 { localError = nil } }
        )) {
            Button(String(localized: "好", bundle: appLocalizationBundle), role: .cancel) { localError = nil }
        } message: {
            Text(localError ?? "")
        }
    }

    #if os(macOS)
    private var desktopSettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !settings.isEnabled {
                    // 未启用时展示与翻译/转写一致的标准 ContentUnavailableView
                    ContentUnavailableView {
                        Label(String(localized: "未启用 iCloud 同步", bundle: appLocalizationBundle), systemImage: "icloud.slash")
                    } description: {
                        Text(String(localized: "通过 iCloud Drive 目录跨设备同步您的任务项目与字幕成果。", bundle: appLocalizationBundle))
                    } actions: {
                        Button {
                            isSelectingFolder = true
                        } label: {
                            Label(String(localized: "选择同步文件夹…", bundle: appLocalizationBundle), systemImage: "folder.badge.plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(settings.isChanging || isProcessing)
                    }
                    .padding(.vertical, 60)
                    .frame(maxWidth: .infinity)
                } else {
                    // 1. 同步状态与目录
                    Text(String(localized: "同步状态与目录", bundle: appLocalizationBundle))
                        .font(.headline)
                        .foregroundStyle(.secondary)

                    folderLocationCard

                    // 2. 媒体同步策略
                    Text(String(localized: "媒体同步策略", bundle: appLocalizationBundle))
                        .font(.headline)
                        .foregroundStyle(.secondary)

                    mediaSyncPolicyCard

                    // 3. 实时同步统计
                    Text(String(localized: "实时同步状态与统计", bundle: appLocalizationBundle))
                        .font(.headline)
                        .foregroundStyle(.secondary)

                    liveMonitorCard

                    // 4. 底部管理操作
                    HStack {
                        Spacer()
                        Button(role: .destructive) {
                            showDisableConfirmation = true
                        } label: {
                            Text(String(localized: "关闭 iCloud 同步", bundle: appLocalizationBundle))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .disabled(settings.isChanging || isProcessing)
                    }
                    .padding(.top, 6)
                }

                if let error = settings.errorMessage ?? localError {
                    errorBanner(error)
                }
            }
            .padding(24)
        }
    }
    #endif

    #if os(iOS)
    private var mobileSettings: some View {
        Form {
            if settings.isEnabled {
                Section {
                    if let folder = settings.folderURL {
                        HStack(spacing: 12) {
                            Label(folder.lastPathComponent, systemImage: "folder")
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            StatusSignal(kind: .ready)
                                .accessibilityLabel(String(localized: "已启用", bundle: appLocalizationBundle))
                                .fixedSize()
                        }
                    }
                    Button(String(localized: "更换文件夹…", bundle: appLocalizationBundle)) {
                        isSelectingFolder = true
                    }
                    .disabled(settings.isChanging || settings.isCopyingOriginalMedia || isProcessing)
                } header: {
                    Text(String(localized: "目标同步文件夹", bundle: appLocalizationBundle))
                }

                Section {
                    Toggle(String(localized: "同步原音视频媒体文件", bundle: appLocalizationBundle), isOn: Binding(
                        get: { settings.syncOriginalMedia },
                        set: { setOriginalMediaSync($0) }
                    ))
                    .disabled(settings.isChanging || settings.isCopyingOriginalMedia || isProcessing)

                    if settings.isCopyingOriginalMedia {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(String(localized: "正在同步原媒体文件…", bundle: appLocalizationBundle))
                                .font(.subheadline)
                            Spacer()
                            Button(String(localized: "取消", bundle: appLocalizationBundle)) {
                                settings.cancelOriginalMediaUpload()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    } else if settings.syncOriginalMedia {
                        Button(String(localized: "重试原媒体上传", bundle: appLocalizationBundle), systemImage: "arrow.clockwise") {
                            retryOriginalMediaUpload()
                        }
                        .disabled(settings.isChanging || isProcessing)
                    }
                } footer: {
                    Text(String(localized: "任务与字幕自动同步，音视频文件可选。", bundle: appLocalizationBundle))
                }

                Section(String(localized: "同步状态", bundle: appLocalizationBundle)) {
                    let counts = settings.fileStates.reduce(into: (tasks: 0, media: 0, uploads: 0, downloads: 0, conflicts: 0)) { counts, file in
                        if file.key.pathExtension == "voxline" { counts.tasks += 1 }
                        else { counts.media += 1 }
                        switch file.value {
                        case .uploading, .waitingForUpload: counts.uploads += 1
                        case .downloading, .notDownloaded: counts.downloads += 1
                        case .conflict: counts.conflicts += 1
                        default: break
                        }
                    }
                    LabeledContent(String(localized: "任务文档", bundle: appLocalizationBundle), value: counts.tasks.formatted())
                    LabeledContent(String(localized: "原媒体文件", bundle: appLocalizationBundle), value: counts.media.formatted())
                    if counts.uploads > 0 {
                        LabeledContent(String(localized: "上传中", bundle: appLocalizationBundle), value: counts.uploads.formatted())
                    }
                    if counts.downloads > 0 {
                        LabeledContent(String(localized: "下载中", bundle: appLocalizationBundle), value: counts.downloads.formatted())
                    }
                    if counts.conflicts > 0 {
                        LabeledContent(String(localized: "版本冲突", bundle: appLocalizationBundle), value: counts.conflicts.formatted())
                            .foregroundStyle(.orange)
                    }
                }

                Section {
                    Button(String(localized: "关闭 iCloud 同步", bundle: appLocalizationBundle), role: .destructive) {
                        showDisableConfirmation = true
                    }
                    .disabled(settings.isChanging || isProcessing)
                }
            } else {
                Section {
                    Label(String(localized: "未启用 iCloud 同步", bundle: appLocalizationBundle), systemImage: "icloud.slash")
                        .foregroundStyle(.secondary)
                    Button(String(localized: "选择同步文件夹…", bundle: appLocalizationBundle), systemImage: "folder.badge.plus") {
                        isSelectingFolder = true
                    }
                    .disabled(settings.isChanging || isProcessing)
                } footer: {
                    Text(String(localized: "通过 iCloud Drive 目录跨设备同步您的任务项目与字幕成果。", bundle: appLocalizationBundle))
                }
            }

            if let error = settings.errorMessage {
                Section(String(localized: "同步异常", bundle: appLocalizationBundle)) {
                    Text(error).font(.subheadline).textSelection(.enabled)
                    Button(String(localized: "重试 / 刷新", bundle: appLocalizationBundle), systemImage: "arrow.clockwise") {
                        retryPublication()
                    }
                    .disabled(settings.isChanging || isProcessing)
                }
            }
        }
        .navigationTitle(String(localized: "iCloud 同步", bundle: appLocalizationBundle))
        .navigationBarTitleDisplayMode(.inline)
    }
    #endif

    #if os(macOS)
    // MARK: - Folder Location Card
    private var folderLocationCard: some View {
        Group {
            if let folder = settings.folderURL {
                HStack(alignment: .center, spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color.blue.opacity(0.18), Color.blue.opacity(0.08)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.blue.opacity(0.24), lineWidth: 0.8)
                            )
                        Image(systemName: "folder.fill")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.blue)
                    }
                    .frame(width: 42, height: 42)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(folder.lastPathComponent)
                                .font(.system(size: 15, weight: .semibold))

                            HStack(spacing: 4) {
                                Circle().fill(Color.green).frame(width: 6, height: 6)
                                Text(String(localized: "已启用", bundle: appLocalizationBundle))
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.green)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.12), in: .capsule)
                            .overlay(Capsule().strokeBorder(Color.green.opacity(0.25), lineWidth: 0.6))
                        }

                        Text(folder.path)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }

                    Spacer()

                    HStack(spacing: 8) {
                        Button(String(localized: "在访达中显示", bundle: appLocalizationBundle)) {
                            NSWorkspace.shared.activateFileViewerSelecting([folder])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button(String(localized: "更换文件夹…", bundle: appLocalizationBundle)) {
                            isSelectingFolder = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(settings.isChanging || settings.isCopyingOriginalMedia || isProcessing)
                    }
                }
                .padding(14)
                .nativeControlSurface()
            }
        }
    }

    // MARK: - Media Sync Policy Card
    private var mediaSyncPolicyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(String(localized: "同步原音视频媒体文件", bundle: appLocalizationBundle))
                        .font(.subheadline.weight(.medium))

                    Text(settings.syncOriginalMedia
                        ? String(localized: "完整镜像模式：音视频文件将同步至云端，供其他设备直接播放，消耗较多云盘空间。", bundle: appLocalizationBundle)
                        : String(localized: "节省空间模式：仅同步任务配置与字幕文字，原始音视频保留在本地。", bundle: appLocalizationBundle))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Toggle("", isOn: Binding(
                    get: { settings.syncOriginalMedia },
                    set: { setOriginalMediaSync($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(settings.isChanging || settings.isCopyingOriginalMedia || isProcessing)
            }

            if settings.isCopyingOriginalMedia {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "正在同步原媒体文件…", bundle: appLocalizationBundle))
                        .font(.caption)
                        .foregroundStyle(Color.voxlineAccent)
                    Spacer()
                    Button(String(localized: "取消", bundle: appLocalizationBundle)) {
                        settings.cancelOriginalMediaUpload()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.top, 2)
            } else if settings.syncOriginalMedia {
                HStack {
                    Spacer()
                    Button(String(localized: "重试原媒体上传", bundle: appLocalizationBundle), systemImage: "arrow.clockwise") {
                        retryOriginalMediaUpload()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(settings.isChanging || settings.isCopyingOriginalMedia || isProcessing)
                }
                .padding(.top, 2)
            }
        }
        .padding(14)
        .nativeControlSurface()
    }

    // MARK: - Live Sync Monitor Card
    private var liveMonitorCard: some View {
        var taskCount = 0
        var mediaCount = 0
        var conflictCount = 0
        var uploadingCount = 0
        var downloadingCount = 0
        for (url, state) in settings.fileStates {
            if url.pathExtension == "voxline" { taskCount += 1 } else { mediaCount += 1 }
            switch state {
            case .conflict: conflictCount += 1
            case .uploading, .waitingForUpload: uploadingCount += 1
            case .downloading, .notDownloaded: downloadingCount += 1
            default: break
            }
        }
        return VStack(alignment: .leading, spacing: 10) {

            HStack(spacing: 20) {
                HStack(spacing: 7) {
                    Image(systemName: "doc.text.fill")
                        .foregroundStyle(.blue)
                        .font(.callout)
                    Text(String(localized: "任务文档", bundle: appLocalizationBundle))
                        .foregroundStyle(.secondary)
                    Text("\(taskCount)")
                        .font(.callout.weight(.semibold).monospacedDigit())
                }

                Divider().frame(height: 14)

                HStack(spacing: 7) {
                    Image(systemName: "film.fill")
                        .foregroundStyle(.purple)
                        .font(.callout)
                    Text(String(localized: "原媒体文件", bundle: appLocalizationBundle))
                        .foregroundStyle(.secondary)
                    Text("\(mediaCount)")
                        .font(.callout.weight(.semibold).monospacedDigit())
                }

                Divider().frame(height: 14)

                HStack(spacing: 7) {
                    Image(systemName: "arrow.up.arrow.down")
                        .foregroundStyle(uploadingCount + downloadingCount > 0 ? Color.voxlineAccent : .secondary)
                        .font(.callout)
                    Text(String(localized: "传输中", bundle: appLocalizationBundle))
                        .foregroundStyle(.secondary)
                    Text("\(uploadingCount + downloadingCount)")
                        .font(.callout.weight(.semibold).monospacedDigit())
                }

                Spacer()
            }
            .font(.callout)

            if conflictCount > 0 {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    Text(String(localized: "检测到 \(conflictCount) 个版本冲突文档，可在任务列表中点击“解决冲突”进行合并。", bundle: appLocalizationBundle))
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: .rect(cornerRadius: 8))
            }
        }
        .padding(14)
        .nativeControlSurface()
    }

    // MARK: - Error Banner
    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.octagon.fill")
                .foregroundStyle(.red)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "同步异常", bundle: appLocalizationBundle))
                    .font(.subheadline.bold())
                    .foregroundStyle(.red)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            Button(String(localized: "重试 / 刷新", bundle: appLocalizationBundle)) {
                retryPublication()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(14)
        .background(Color.red.opacity(0.08), in: .rect(cornerRadius: 12))
    }

    #endif

    // MARK: - Migration Sheet & Helpers
    private func prepareMigration(for folder: URL) {
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }

        do {
            let summary = try settings.migrationSummary()
            pendingFolderURL = folder
            pendingSummary = summary
            syncOriginalsInMigration = false
            showMigrationSheet = true
        } catch {
            localError = String(localized: "迁移检查失败：\(error.localizedDescription)", bundle: appLocalizationBundle)
        }
    }

    @ViewBuilder
    private func migrationConfirmationSheet(folder: URL, summary: TaskSyncCoordinator.MigrationSummary) -> some View {
        #if os(iOS)
        NavigationStack {
            migrationForm(folder: folder, summary: summary)
                .navigationTitle(String(localized: "启用 iCloud 文件夹同步", bundle: appLocalizationBundle))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "取消", bundle: appLocalizationBundle)) {
                            showMigrationSheet = false
                            pendingFolderURL = nil
                            pendingSummary = nil
                        }
                        .disabled(isProcessing)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(String(localized: "迁移并启用", bundle: appLocalizationBundle)) {
                            commitEnable(folder: folder, originals: syncOriginalsInMigration)
                        }
                        .bold()
                        .disabled(isProcessing)
                    }
                }
        }
        .interactiveDismissDisabled(isProcessing)
        #elseif os(macOS)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.blue.opacity(0.12))
                    Image(systemName: "icloud")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.blue)
                }
                .frame(width: 24, height: 24)
                Text(String(localized: "启用 iCloud 文件夹同步", bundle: appLocalizationBundle))
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background {
                Color(nsColor: .windowBackgroundColor).opacity(0.7)
                    .background(.regularMaterial)
            }
            .overlay(alignment: .bottom) {
                Rectangle().fill(Color(nsColor: .separatorColor).opacity(0.4)).frame(height: 1)
            }

            migrationForm(folder: folder, summary: summary)

            HStack {
                Spacer()
                Button(String(localized: "取消", bundle: appLocalizationBundle)) {
                    showMigrationSheet = false
                    pendingFolderURL = nil
                    pendingSummary = nil
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isProcessing)

                Button(String(localized: "迁移并启用", bundle: appLocalizationBundle)) {
                    commitEnable(folder: folder, originals: syncOriginalsInMigration)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isProcessing)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background {
                Color(nsColor: .windowBackgroundColor).opacity(0.7)
                    .background(.regularMaterial)
            }
            .overlay(alignment: .top) {
                Rectangle().fill(Color(nsColor: .separatorColor).opacity(0.4)).frame(height: 1)
            }
        }
        .frame(minWidth: 460, minHeight: 380)
        #endif
    }

    private func migrationForm(folder: URL, summary: TaskSyncCoordinator.MigrationSummary) -> some View {
        Form {
            Section(String(localized: "目标同步文件夹", bundle: appLocalizationBundle)) {
                HStack {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(.blue)
                    Text(folder.lastPathComponent)
                        .font(.headline)
                }
                Text(folder.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(String(localized: "本地成果迁移", bundle: appLocalizationBundle)) {
                HStack {
                    Text(String(localized: "任务文档数", bundle: appLocalizationBundle))
                    Spacer()
                    Text(String(localized: "\(summary.taskCount) 个", bundle: appLocalizationBundle))
                        .bold()
                }
                HStack {
                    Text(String(localized: "关联原媒体文件", bundle: appLocalizationBundle))
                    Spacer()
                    Text(String(localized: "\(summary.mediaCount) 个 (\(ByteCountFormatter.string(fromByteCount: summary.mediaBytes, countStyle: .file)))", bundle: appLocalizationBundle))
                        .bold()
                }
            }

            Section(String(localized: "原媒体同步选项", bundle: appLocalizationBundle)) {
                Toggle(String(localized: "同时复制并同步原音视频文件", bundle: appLocalizationBundle), isOn: $syncOriginalsInMigration)
                Text(String(localized: "同时将源音视频上传至云端供其他设备直接下载（需要较多存储与网络带宽）。", bundle: appLocalizationBundle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func setOriginalMediaSync(_ enabled: Bool) {
        isProcessing = true
        Task {
            defer { isProcessing = false }
            do { try await settings.setOriginalMediaSync(enabled) }
            catch { localError = error.localizedDescription }
        }
    }

    private func retryOriginalMediaUpload() {
        isProcessing = true
        Task {
            defer { isProcessing = false }
            do { try await settings.retryOriginalMediaUpload() }
            catch { localError = error.localizedDescription }
        }
    }

    private func commitEnable(folder: URL, originals: Bool) {
        isProcessing = true
        localError = nil
        Task {
            do {
                try await settings.enable(folder: folder, originals: originals)
                isProcessing = false
                showMigrationSheet = false
                pendingFolderURL = nil
                pendingSummary = nil
            } catch {
                isProcessing = false
                localError = error.localizedDescription
            }
        }
    }

    private func retryPublication() {
        isProcessing = true
        localError = nil
        Task {
            defer { isProcessing = false }
            do { try await settings.retryPublicationAsync() }
            catch { localError = error.localizedDescription }
        }
    }

    private func disableSync() {
        isProcessing = true
        localError = nil
        Task {
            defer { isProcessing = false }
            do { try await settings.disableAsync() }
            catch { localError = error.localizedDescription }
        }
    }
}
