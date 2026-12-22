import SwiftUI
import VoxlineCore
import VoxlineMedia
import VoxlineWorkflow

public struct StorageManagementView: View {
    private let manager: LocalStorageManager
    private let onOpenModels: (() -> Void)?

    @State private var inventory: LocalStorageInventory?
    @State private var isScanning = false
    @State private var isCleaning = false
    @State private var scanError: String?
    @State private var lastOutcome: StorageCleanupOutcome?
    @State private var scanTask: Task<Void, Never>?

    @State private var mediaSearch = ""
    @State private var sortBySize = true
    @State private var selectedMediaURLs = Set<URL>()
    @State private var selectedCacheIDs = Set<ProcessingCacheEntry.ID>()
    @State private var selectedUnusedMedia = Set<URL>()
    @State private var selectedUnusedCaches = Set<ProcessingCacheEntry.ID>()
    @State private var selectedUnusedAssociations = Set<URL>()

    @State private var showRemoveMediaConfirm = false
    @State private var alsoClearCachesOnMediaRemoval = false
    @State private var showClearCachesConfirm = false
    @State private var showCleanUnusedConfirm = false

    public init(manager: LocalStorageManager? = nil, onOpenModels: (() -> Void)? = nil) {
        if let manager {
            self.manager = manager
        } else {
            #if os(macOS)
            self.manager = LocalStorageManager(
                library: TaskLibrary.shared,
                queue: TaskProcessingQueue.shared,
                syncCoordinator: TaskSyncCoordinator.shared,
                managedMedia: .shared
            )
            #else
            self.manager = LocalStorageManager(
                library: IOSTaskLibrary.shared.storage,
                queue: IOSTaskLibrary.shared.queue,
                syncCoordinator: TaskSyncCoordinator.shared,
                managedMedia: .shared
            )
            #endif
        }
        self.onOpenModels = onOpenModels
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                overviewCard

                if let outcome = lastOutcome {
                    outcomeBanner(outcome)
                }

                if let scanError {
                    InlineBanner(scanError, tone: .error, icon: "exclamationmark.triangle")
                }

                if let inventory {
                    if inventory.hasUndownloadedCloudTask {
                        InlineBanner(
                            L("检测到尚未下载到本机的 iCloud 任务。为避免误删被引用的文件，已暂停未使用文件与受管副本的清理，请先下载任务后再重新扫描。"),
                            tone: .warning, icon: "icloud.and.arrow.down"
                        )
                    }
                    if !inventory.warnings.isEmpty {
                        warningsCard(inventory.warnings)
                    }

                    managedMediaSection(inventory)
                    processingCachesSection(inventory)
                    unusedFilesSection(inventory)
                    readOnlyCategoriesSection(inventory)
                } else if isScanning {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(L("正在扫描本机存储…")).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 60)
                }
            }
            .padding(24)
        }
        #if os(iOS)
        .navigationTitle(L("存储管理"))
        #endif
        .onAppear { startScan() }
        .onDisappear { scanTask?.cancel(); scanTask = nil }
        .sheet(isPresented: $showRemoveMediaConfirm) { removeMediaConfirmSheet }
        .confirmationDialog(
            L("清理 \(selectedCacheIDs.count) 项处理缓存？"),
            isPresented: $showClearCachesConfirm,
            titleVisibility: .visible
        ) {
            Button(L("清理处理缓存"), role: .destructive) { executeClearCaches() }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(L("预计释放约 \(formatBytes(selectedCacheBytes))。将保留本地媒体、任务与字幕；后续重新处理可能需要重新提取音频或再次调用收费转写服务。"))
        }
        .confirmationDialog(
            L("清理 \(selectedUnusedCount) 个未使用的文件？"),
            isPresented: $showCleanUnusedConfirm,
            titleVisibility: .visible
        ) {
            Button(L("清理未使用的文件"), role: .destructive) { executeCleanUnused() }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(L("预计释放约 \(formatBytes(selectedUnusedBytes))。仅移除经确认无任务引用且未在使用的本机文件。"))
        }
    }

    // MARK: - Overview

    private var overviewCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Label(L("本机存储空间"), systemImage: "internaldrive").font(.headline)
                Spacer()
                if isScanning || isCleaning {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(isCleaning ? L("正在清理…") : L("扫描中…")).font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Button { startScan() } label: { Label(L("重新扫描"), systemImage: "arrow.clockwise") }
                        .buttonStyle(.bordered).controlSize(.small)
                }
            }

            if let inventory {
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(inventory.isTotalComplete ? L("已统计本机占用") : L("部分已统计占用"))
                            .font(.caption).foregroundStyle(.secondary)
                        Text(formatBytes(inventory.totalMeasuredBytes))
                            .font(.title3.bold().monospacedDigit())
                    }
                    if let available = inventory.availableDiskBytes {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("设备可用空间")).font(.caption).foregroundStyle(.secondary)
                            Text(formatBytes(available)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }

                StorageBreakdownBar(
                    totalDiskBytes: max(inventory.totalMeasuredBytes, 1),
                    segments: [
                        StorageSegment(title: L("本地媒体"), byteCount: inventory.managedMediaBytes, color: .blue),
                        StorageSegment(title: L("处理缓存"), byteCount: inventory.processingCacheBytes, color: .orange),
                        StorageSegment(title: L("模型文件"), byteCount: inventory.modelBytes, color: .purple),
                        StorageSegment(title: L("任务与字幕"), byteCount: inventory.taskDocumentsBytes, color: .teal)
                    ]
                ) {
                    EmptyView()
                }

                Text(L("仅统计当前设备的受管文件与缓存，不含云端原件、外部文件、照片图库原件及导出成品。"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .nativeControlSurface(cornerRadius: 12)
    }

    private func warningsCard(_ warnings: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(L("部分目录扫描存在异常"), systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
                Spacer()
                Button(L("重试")) { startScan() }.buttonStyle(.bordered).controlSize(.small).disabled(isScanning || isCleaning)
            }
            ForEach(warnings.prefix(5), id: \.self) { warning in
                Text(warning).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if warnings.count > 5 {
                Text(L("另有 \(warnings.count - 5) 条警告。")).font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(12)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func outcomeBanner(_ outcome: StorageCleanupOutcome) -> some View {
        let tone: InlineBanner.Tone = outcome.hasFailures ? .error : (outcome.hasSkips ? .warning : .info)
        let icon = outcome.hasFailures ? "exclamationmark.triangle" : (outcome.hasSkips ? "info.circle" : "checkmark.circle")
        var parts: [String] = []
        if outcome.removedCount > 0 {
            parts.append(L("已移除 \(outcome.removedCount) 项，实际释放 \(formatBytes(outcome.reclaimedBytes))。"))
        } else if !outcome.hasFailures {
            parts.append(L("未移除任何文件。"))
        }
        if !outcome.skippedReasons.isEmpty {
            parts.append(outcome.skippedReasons.joined(separator: "；"))
        }
        if !outcome.fileFailures.isEmpty {
            parts.append(L("文件移除失败：\(outcome.fileFailures.joined(separator: "；"))"))
        }
        if !outcome.associationFailures.isEmpty {
            parts.append(L("关联记录清理失败：\(outcome.associationFailures.joined(separator: "；"))"))
        }
        return InlineBanner(parts.joined(separator: " "), tone: tone, icon: icon)
    }

    // MARK: - Managed Media

    private func managedMediaSection(_ inventory: LocalStorageInventory) -> some View {
        let filtered = filteredManagedMedia(inventory.managedMedia)
        let removableIDs = Set(filtered.filter(\.isRemovable).map(\.id))
        let allSelected = !removableIDs.isEmpty && removableIDs.isSubset(of: selectedMediaURLs)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L("本地媒体")).font(.headline)
                Text("(\(inventory.managedMedia.count))").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                if !removableIDs.isEmpty {
                    Button(allSelected ? L("取消全选") : L("全选可移除")) {
                        if allSelected { selectedMediaURLs.subtract(removableIDs) }
                        else { selectedMediaURLs.formUnion(removableIDs) }
                    }
                    .buttonStyle(.borderless).font(.caption)
                }
                Button(role: .destructive) {
                    alsoClearCachesOnMediaRemoval = false
                    showRemoveMediaConfirm = true
                } label: {
                    Text(L("移除所选 (\(selectedMediaURLs.count))"))
                }
                .buttonStyle(.bordered).controlSize(.small)
                .disabled(selectedMediaURLs.isEmpty || isScanning || isCleaning)
            }

            if inventory.managedMedia.isEmpty {
                emptyRow(L("本机受管目录中暂无导入的媒体副本。"))
            } else {
                HStack(spacing: 10) {
                    TextField(L("搜索文件名或关联任务…"), text: $mediaSearch).textFieldStyle(.roundedBorder)
                    Picker(L("排序"), selection: $sortBySize) {
                        Text(L("按大小")).tag(true)
                        Text(L("按名称")).tag(false)
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 150)
                }

                VStack(spacing: 8) {
                    ForEach(filtered) { entry in
                        managedMediaRow(entry)
                    }
                }
            }
        }
    }

    private func managedMediaRow(_ entry: ManagedMediaStorageEntry) -> some View {
        let selected = selectedMediaURLs.contains(entry.id)
        return HStack(alignment: .top, spacing: 10) {
            Button {
                guard entry.isRemovable else { return }
                if selected { selectedMediaURLs.remove(entry.id) } else { selectedMediaURLs.insert(entry.id) }
            } label: {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(entry.isRemovable ? (selected ? Color.voxlineAccent : Color.secondary) : Color.secondary.opacity(0.4))
            }
            .buttonStyle(.plain)
            .disabled(!entry.isRemovable || isCleaning)
            .accessibilityLabel(selected ? L("取消选择") : L("选择"))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(entry.fileName).font(.subheadline.weight(.medium)).lineLimit(1)
                    Text(L("本地副本")).font(.caption2)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.12), in: .capsule)
                        .foregroundStyle(.secondary)
                    if entry.isUnused {
                        Text(L("无任务引用")).font(.caption2)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Color.orange.opacity(0.14), in: .capsule)
                            .foregroundStyle(.orange)
                    }
                }
                if !entry.references.isEmpty {
                    let taskNames = Array(Set(entry.references.map(\.taskTitle))).sorted().joined(separator: "、")
                    Text(L("关联任务：\(taskNames)")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if let reason = entry.protectionReason {
                    Label(protectionLabel(reason), systemImage: "lock.fill")
                        .font(.caption2).foregroundStyle(.orange)
                }
            }
            Spacer()
            Text(formatBytes(entry.byteCount)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(12)
        .nativeControlSurface(cornerRadius: 10)
    }

    // MARK: - Processing Caches

    private func processingCachesSection(_ inventory: LocalStorageInventory) -> some View {
        let removableIDs = Set(inventory.processingCaches.filter(\.isRemovable).map(\.id))
        let allSelected = !removableIDs.isEmpty && removableIDs.isSubset(of: selectedCacheIDs)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L("处理缓存")).font(.headline)
                Text("(\(inventory.processingCaches.count))").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                if !removableIDs.isEmpty {
                    Button(allSelected ? L("取消全选") : L("全选可清理")) {
                        if allSelected { selectedCacheIDs.subtract(removableIDs) }
                        else { selectedCacheIDs.formUnion(removableIDs) }
                    }
                    .buttonStyle(.borderless).font(.caption)
                }
                Button(role: .destructive) { showClearCachesConfirm = true } label: {
                    Text(L("清理所选 (\(selectedCacheIDs.count))"))
                }
                .buttonStyle(.bordered).controlSize(.small)
                .disabled(selectedCacheIDs.isEmpty || isScanning || isCleaning)
            }

            Text(L("清理音频提取或转写缓存后，若后续重新处理，可能需要重新提取音频或再次调用收费转写服务。"))
                .font(.caption).foregroundStyle(.secondary)

            if inventory.processingCaches.isEmpty {
                emptyRow(L("当前没有处理缓存。"))
            } else {
                VStack(spacing: 8) {
                    ForEach(inventory.processingCaches) { entry in
                        cacheRow(entry)
                    }
                }
            }
        }
    }

    private func cacheRow(_ entry: ProcessingCacheEntry) -> some View {
        let selected = selectedCacheIDs.contains(entry.id)
        let kindLabel = entry.kind == .audioExtraction ? L("音频提取缓存") : L("转写缓存")
        return HStack(alignment: .top, spacing: 10) {
            Button {
                guard entry.isRemovable else { return }
                if selected { selectedCacheIDs.remove(entry.id) } else { selectedCacheIDs.insert(entry.id) }
            } label: {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(entry.isRemovable ? (selected ? Color.voxlineAccent : Color.secondary) : Color.secondary.opacity(0.4))
            }
            .buttonStyle(.plain)
            .disabled(!entry.isRemovable || isCleaning)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(kindLabel).font(.subheadline.weight(.medium))
                    if let first = entry.references.first {
                        Text(first.itemTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else if entry.protectionReason != .incompleteScan {
                        Text(L("无任务引用")).font(.caption2)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Color.orange.opacity(0.14), in: .capsule)
                            .foregroundStyle(.orange)
                    }
                }
                if !entry.references.isEmpty {
                    let tasks = Array(Set(entry.references.map(\.taskTitle))).sorted().joined(separator: "、")
                    Text(L("所属任务：\(tasks)")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if let reason = entry.protectionReason {
                    Label(protectionLabel(reason), systemImage: "lock.fill")
                        .font(.caption2).foregroundStyle(.orange)
                }
            }
            Spacer()
            Text(formatBytes(entry.byteCount)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(12)
        .nativeControlSurface(cornerRadius: 10)
    }

    // MARK: - Unused Files Subset

    private func unusedFilesSection(_ inventory: LocalStorageInventory) -> some View {
        let allUnusedMedia = Set(inventory.unusedManagedMedia.map(\.id))
        let allUnusedCaches = Set(inventory.unusedCaches.map(\.id))
        let allUnusedAssoc = Set(inventory.orphanedAssociations.map(\.id))
        let allSelected = inventory.hasUnusedItems
            && allUnusedMedia.isSubset(of: selectedUnusedMedia)
            && allUnusedCaches.isSubset(of: selectedUnusedCaches)
            && allUnusedAssoc.isSubset(of: selectedUnusedAssociations)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L("未使用的文件")).font(.headline)
                if inventory.isReferenceGraphComplete && inventory.hasUnusedItems {
                    Text(formatBytes(inventory.unusedBytes)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                if inventory.isReferenceGraphComplete && inventory.hasUnusedItems {
                    Button(allSelected ? L("取消全选") : L("全选")) {
                        if allSelected {
                            selectedUnusedMedia.removeAll()
                            selectedUnusedCaches.removeAll()
                            selectedUnusedAssociations.removeAll()
                        } else {
                            selectedUnusedMedia = allUnusedMedia
                            selectedUnusedCaches = allUnusedCaches
                            selectedUnusedAssociations = allUnusedAssoc
                        }
                    }
                    .buttonStyle(.borderless).font(.caption)

                    Button(role: .destructive) { showCleanUnusedConfirm = true } label: {
                        Text(L("清理所选 (\(selectedUnusedCount))"))
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(selectedUnusedCount == 0 || isScanning || isCleaning)
                }
            }

            Text(L("属于上方类别中经确认无任务引用的文件子集，总占用中只计一次。"))
                .font(.caption).foregroundStyle(.secondary)

            if !inventory.isReferenceGraphComplete {
                emptyRow(L("任务或媒体关联扫描不完整，暂不列出未使用文件。"))
            } else if !inventory.hasUnusedItems {
                emptyRow(L("未发现孤立或失效的本机文件。"))
            } else {
                VStack(spacing: 8) {
                    ForEach(inventory.unusedManagedMedia) { item in
                        unusedToggleRow(
                            title: item.fileName,
                            subtitle: L("孤立本地副本"),
                            bytes: item.byteCount,
                            isSelected: selectedUnusedMedia.contains(item.id)
                        ) {
                            if selectedUnusedMedia.contains(item.id) { selectedUnusedMedia.remove(item.id) }
                            else { selectedUnusedMedia.insert(item.id) }
                        }
                    }
                    ForEach(inventory.unusedCaches) { item in
                        unusedToggleRow(
                            title: item.kind == .audioExtraction ? L("孤立音频提取缓存") : L("孤立转写缓存"),
                            subtitle: item.mediaID.uuidString,
                            bytes: item.byteCount,
                            isSelected: selectedUnusedCaches.contains(item.id)
                        ) {
                            if selectedUnusedCaches.contains(item.id) { selectedUnusedCaches.remove(item.id) }
                            else { selectedUnusedCaches.insert(item.id) }
                        }
                    }
                    ForEach(inventory.orphanedAssociations) { item in
                        unusedToggleRow(
                            title: item.fileName,
                            subtitle: item.isMissingFile ? L("原文件已不存在的关联记录") : L("无任务引用的关联记录"),
                            bytes: item.byteCount,
                            isSelected: selectedUnusedAssociations.contains(item.id)
                        ) {
                            if selectedUnusedAssociations.contains(item.id) { selectedUnusedAssociations.remove(item.id) }
                            else { selectedUnusedAssociations.insert(item.id) }
                        }
                    }
                }
            }
        }
    }

    private func unusedToggleRow(title: String, subtitle: String, bytes: Int64, isSelected: Bool, toggle: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Button(action: toggle) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(isSelected ? Color.voxlineAccent : .secondary)
            }
            .buttonStyle(.plain).disabled(isCleaning)

            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium)).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text(formatBytes(bytes)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(12)
        .nativeControlSurface(cornerRadius: 10)
    }

    // MARK: - Read-Only Categories

    private func readOnlyCategoriesSection(_ inventory: LocalStorageInventory) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("其他类别")).font(.headline)
            VStack(spacing: 8) {
                HStack {
                    Label(L("语音识别模型"), systemImage: "cpu").font(.subheadline)
                    Spacer()
                    Text(formatBytes(inventory.modelBytes)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    #if os(macOS)
                    if let onOpenModels {
                        Button(L("管理模型"), action: onOpenModels).buttonStyle(.bordered).controlSize(.small)
                    }
                    #else
                    NavigationLink(L("管理模型")) { ModelManagementView() }.font(.subheadline)
                    #endif
                }
                .padding(12).nativeControlSurface(cornerRadius: 10)

                HStack {
                    Label(L("任务与字幕文档"), systemImage: "doc.text").font(.subheadline)
                    Spacer()
                    Text(formatBytes(inventory.taskDocumentsBytes)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    Text(L("只读")).font(.caption2).foregroundStyle(.tertiary)
                }
                .padding(12).nativeControlSurface(cornerRadius: 10)
            }
        }
    }

    // MARK: - Remove Managed Media Confirmation Sheet

    private var removeMediaConfirmSheet: some View {
        let selectedEntries = (inventory?.managedMedia ?? []).filter { selectedMediaURLs.contains($0.id) }
        let mediaBytes = selectedEntries.reduce(0) { $0 + $1.byteCount }
        let affectedTaskNames = Array(Set(selectedEntries.flatMap(\.references).map(\.taskTitle))).sorted()
        let relatedCacheBytes = optionalCacheBytes(for: selectedEntries)

        return ModalSheetScaffold(
            title: L("移除 \(selectedEntries.count) 个本地媒体文件？"),
            icon: "trash", width: 480, minHeight: 280, maxHeight: 460
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(L("将保留任务、字幕和校对记录。再次播放或导出视频时，可能需要重新关联媒体。"))
                        .font(.callout)

                    LabeledContent(L("预计释放本地媒体"), value: formatBytes(mediaBytes))
                        .font(.subheadline)

                    if !affectedTaskNames.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L("受影响的任务（\(affectedTaskNames.count)）")).font(.caption.bold()).foregroundStyle(.secondary)
                            ForEach(affectedTaskNames, id: \.self) { name in
                                Text("• \(name)").font(.caption)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    if relatedCacheBytes > 0 {
                        Toggle(isOn: $alsoClearCachesOnMediaRemoval) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("同时清理对应的可重建处理缓存（额外约 \(formatBytes(relatedCacheBytes))）")).font(.subheadline)
                                Text(L("保留待恢复转写证据；不影响其他任务正在使用的缓存。")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(18)
            }
        } footerLeading: {
            Button(L("取消")) { showRemoveMediaConfirm = false }
        } footerTrailing: {
            Button(L("移除本地媒体"), role: .destructive) {
                showRemoveMediaConfirm = false
                executeRemoveManagedMedia(entries: selectedEntries, alsoClearCaches: alsoClearCachesOnMediaRemoval)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
    }

    // MARK: - Actions

    private func startScan() {
        scanTask?.cancel()
        isScanning = true
        scanError = nil
        scanTask = Task {
            defer { isScanning = false }
            do {
                let result = try await manager.scan()
                guard !Task.isCancelled else { return }
                inventory = result
                pruneSelections(against: result)
            } catch is CancellationError {
                return
            } catch {
                scanError = error.localizedDescription
            }
        }
    }

    private func executeRemoveManagedMedia(entries: [ManagedMediaStorageEntry], alsoClearCaches: Bool) {
        let targets = Dictionary(uniqueKeysWithValues: entries.map { ($0.containerURL, $0.referencedTaskIDs) })
        isCleaning = true
        Task {
            defer { isCleaning = false }
            do {
                lastOutcome = try await manager.removeManagedMedia(expectedTaskIDsByContainer: targets, alsoClearCaches: alsoClearCaches)
                selectedMediaURLs.removeAll()
                startScan()
            } catch {
                scanError = error.localizedDescription
            }
        }
    }

    private func executeClearCaches() {
        let ids = selectedCacheIDs
        isCleaning = true
        Task {
            defer { isCleaning = false }
            do {
                lastOutcome = try await manager.clearProcessingCaches(selectedIDs: ids)
                selectedCacheIDs.removeAll()
                startScan()
            } catch {
                scanError = error.localizedDescription
            }
        }
    }

    private func executeCleanUnused() {
        let media = selectedUnusedMedia
        let caches = selectedUnusedCaches
        let assocs = selectedUnusedAssociations
        isCleaning = true
        Task {
            defer { isCleaning = false }
            do {
                lastOutcome = try await manager.cleanUnusedFiles(managedContainers: media, caches: caches, associations: assocs)
                selectedUnusedMedia.removeAll()
                selectedUnusedCaches.removeAll()
                selectedUnusedAssociations.removeAll()
                startScan()
            } catch {
                scanError = error.localizedDescription
            }
        }
    }

    // MARK: - Helpers

    private func pruneSelections(against inventory: LocalStorageInventory) {
        selectedMediaURLs.formIntersection(Set(inventory.managedMedia.filter(\.isRemovable).map(\.id)))
        selectedCacheIDs.formIntersection(Set(inventory.processingCaches.filter(\.isRemovable).map(\.id)))
        selectedUnusedMedia.formIntersection(Set(inventory.unusedManagedMedia.map(\.id)))
        selectedUnusedCaches.formIntersection(Set(inventory.unusedCaches.map(\.id)))
        selectedUnusedAssociations.formIntersection(Set(inventory.orphanedAssociations.map(\.id)))
    }

    private func filteredManagedMedia(_ items: [ManagedMediaStorageEntry]) -> [ManagedMediaStorageEntry] {
        let query = mediaSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = query.isEmpty ? items : items.filter { entry in
            entry.fileName.localizedCaseInsensitiveContains(query)
                || entry.references.contains { $0.taskTitle.localizedCaseInsensitiveContains(query) }
        }
        return filtered.sorted { lhs, rhs in
            if sortBySize && lhs.byteCount != rhs.byteCount { return lhs.byteCount > rhs.byteCount }
            return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
        }
    }

    private var selectedCacheBytes: Int64 {
        (inventory?.processingCaches ?? []).filter { selectedCacheIDs.contains($0.id) }.reduce(0) { $0 + $1.byteCount }
    }

    private var selectedUnusedCount: Int {
        selectedUnusedMedia.count + selectedUnusedCaches.count + selectedUnusedAssociations.count
    }

    private var selectedUnusedBytes: Int64 {
        guard let inventory else { return 0 }
        let media = inventory.unusedManagedMedia.filter { selectedUnusedMedia.contains($0.id) }.reduce(0) { $0 + $1.byteCount }
        let caches = inventory.unusedCaches.filter { selectedUnusedCaches.contains($0.id) }.reduce(0) { $0 + $1.byteCount }
        let assocs = inventory.orphanedAssociations.filter { selectedUnusedAssociations.contains($0.id) }.reduce(0) { $0 + $1.byteCount }
        return media + caches + assocs
    }

    private func optionalCacheBytes(for entries: [ManagedMediaStorageEntry]) -> Int64 {
        guard let inventory else { return 0 }
        let selectedContainerKeys = Set(entries.map { $0.containerURL.standardizedFileURL })
        let mediaIDs = Set(entries.flatMap(\.referencedMediaIDs))
        let stillReferenced = Set(
            inventory.managedMedia
                .filter { !selectedContainerKeys.contains($0.containerURL.standardizedFileURL) }
                .flatMap(\.referencedMediaIDs)
        )
        return inventory.processingCaches
            .filter { $0.isRemovable && mediaIDs.contains($0.mediaID) && !stillReferenced.contains($0.mediaID) }
            .reduce(0) { $0 + $1.byteCount }
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14).nativeControlSurface(cornerRadius: 10)
    }

    private func protectionLabel(_ reason: StorageProtectionReason) -> String {
        switch reason {
        case .inUse: L("正在使用中（播放、导出、下载或导入草稿）")
        case .queuedOrRunning: L("任务正在队列中运行或排队")
        case .syncUploading: L("正在同步上传至 iCloud")
        case .incompleteTranscription: L("任务转写尚未完成，仍依赖此原件")
        case .pendingRecoveryEvidence: L("保留待恢复的转写证据")
        case .incompleteScan: L("任务或媒体关联扫描不完整")
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
