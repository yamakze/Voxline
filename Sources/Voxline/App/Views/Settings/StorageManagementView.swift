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
    @State private var scanID = UUID()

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

                    StorageGroup(title: L("本地媒体"), count: inventory.managedMedia.count,
                                 size: formatBytes(inventory.managedMediaBytes)) {
                        managedMediaSection(inventory)
                    }
                    StorageGroup(title: L("处理缓存"), count: inventory.processingCaches.count,
                                 size: formatBytes(inventory.processingCacheBytes)) {
                        processingCachesSection(inventory)
                    }
                    StorageGroup(title: L("未使用的文件"), count: inventory.unusedManagedMedia.count
                                 + inventory.unusedCaches.count + inventory.orphanedAssociations.count,
                                 size: inventory.isReferenceGraphComplete ? formatBytes(inventory.unusedBytes) : nil) {
                        unusedFilesSection(inventory)
                    }
                    let sync = TaskSyncCoordinator.shared
                    let downloads = sync.downloadedOriginals
                    if !downloads.isEmpty {
                        DisclosureGroup(L("已下载的 iCloud 原媒体")) {
                            Text(L("移除下载仅释放本机空间，原文件保留在 iCloud。")).font(.caption).foregroundStyle(.secondary)
                            ForEach(downloads.indices, id: \.self) { index in
                                let media = downloads[index]
                                HStack {
                                    Text(media.fileName).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text(formatBytes(media.byteCount)).foregroundStyle(.secondary)
                                    Button(L("移除下载")) {
                                        isCleaning = true
                                        Task {
                                            defer { isCleaning = false }
                                            do { try await sync.evictOriginal(media); scanID = UUID() }
                                            catch { scanError = error.localizedDescription }
                                        }
                                    }.controlSize(.small)
                                }
                            }
                        }
                    }
                    readOnlyCategoriesSection(inventory)
                } else if isScanning {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(L("正在扫描本机存储…")).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 60)
                }
            }
            #if os(iOS)
            .padding(.horizontal, 16).padding(.vertical, 12)
            #else
            .frame(maxWidth: SettingsWidth.management).padding(24).frame(maxWidth: .infinity)
            #endif
        }
        #if os(iOS)
        .navigationTitle(L("存储管理")).navigationBarTitleDisplayMode(.inline)
        #endif
        .disabled(isCleaning)
        .task(id: scanID) {
            isScanning = true
            scanError = nil
            defer { if !Task.isCancelled { isScanning = false } }
            do {
                let result = try await manager.scan()
                try Task.checkCancellation()
                inventory = result
                pruneSelections(against: result)
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { scanError = error.localizedDescription }
            }
        }
        .sheet(isPresented: $showRemoveMediaConfirm) { removeMediaConfirmSheet }
        .confirmationDialog(
            L("清理 \(selectedCacheIDs.count) 项处理缓存？"),
            isPresented: $showClearCachesConfirm,
            titleVisibility: .visible
        ) {
            Button(L("清理处理缓存"), role: .destructive) {
                clean { [selectedCacheIDs] in try await manager.clearProcessingCaches(selectedIDs: selectedCacheIDs) }
            }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(L("预计释放约 \(formatBytes(selectedCacheBytes))。将保留本地媒体、任务与字幕；后续重新处理可能需要重新提取音频或再次调用收费转写服务。"))
        }
        .confirmationDialog(
            L("清理 \(selectedUnusedCount) 个未使用的文件？"),
            isPresented: $showCleanUnusedConfirm,
            titleVisibility: .visible
        ) {
            Button(L("清理未使用的文件"), role: .destructive) {
                clean { [selectedUnusedMedia, selectedUnusedCaches, selectedUnusedAssociations] in
                    try await manager.cleanUnusedFiles(managedContainers: selectedUnusedMedia, caches: selectedUnusedCaches,
                                                       associations: selectedUnusedAssociations)
                }
            }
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
                    Button { scanID = UUID() } label: { Label(L("重新扫描"), systemImage: "arrow.clockwise") }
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
        .settingsGroup()
    }

    private func warningsCard(_ warnings: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(L("部分目录扫描存在异常"), systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
                Spacer()
                Button(L("重试")) { scanID = UUID() }.buttonStyle(.bordered).controlSize(.small).disabled(isScanning || isCleaning)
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
            parts.append(L("已移除 \(outcome.removedCount) 项，共 \(formatBytes(outcome.reclaimedBytes))。"))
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
                if !selectedMediaURLs.isEmpty { Text(formatBytes(selectedMediaBytes)).font(.caption.monospacedDigit()) }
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
                #if os(iOS)
                let searchLayout = AnyLayout(VStackLayout(spacing: 10))
                #else
                let searchLayout = AnyLayout(HStackLayout(spacing: 10))
                #endif
                searchLayout {
                    TextField(L("搜索文件名或关联任务…"), text: $mediaSearch).textFieldStyle(.roundedBorder)
                    Picker(L("排序"), selection: $sortBySize) {
                        Text(L("按大小")).tag(true)
                        Text(L("按名称")).tag(false)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    #if os(macOS)
                    .frame(width: 150)
                    #endif
                }

                if filtered.isEmpty {
                    emptyRow(L("没有匹配的媒体，请尝试其他文件名或任务名。"))
                }
                StorageRows(count: filtered.count) { limit in
                    ForEach(filtered.prefix(limit)) { entry in
                        managedMediaRow(entry)
                    }
                }
            }
        }
    }

    private func managedMediaRow(_ entry: ManagedMediaStorageEntry) -> some View {
        storageRow(id: entry.id, selection: $selectedMediaURLs, title: entry.fileName,
                   detail: L("本地副本"), bytes: entry.byteCount, references: entry.references,
                   unused: entry.isUnused, protection: entry.protectionReason)
    }

    private func processingCachesSection(_ inventory: LocalStorageInventory) -> some View {
        let removableIDs = Set(inventory.processingCaches.filter(\.isRemovable).map(\.id))
        let allSelected = !removableIDs.isEmpty && removableIDs.isSubset(of: selectedCacheIDs)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                if !selectedCacheIDs.isEmpty { Text(formatBytes(selectedCacheBytes)).font(.caption.monospacedDigit()) }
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
                StorageRows(count: inventory.processingCaches.count) { limit in
                    ForEach(inventory.processingCaches.prefix(limit)) { entry in
                        cacheRow(entry)
                    }
                }
            }
        }
    }

    private func cacheRow(_ entry: ProcessingCacheEntry) -> some View {
        storageRow(id: entry.id, selection: $selectedCacheIDs,
                   title: entry.kind == .audioExtraction ? L("音频提取缓存") : L("转写缓存"),
                   detail: entry.references.first?.itemTitle, bytes: entry.byteCount,
                   references: entry.references, unused: entry.isUnused, protection: entry.protectionReason)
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
                if inventory.isReferenceGraphComplete && inventory.hasUnusedItems {
                    if selectedUnusedCount > 0 { Text(formatBytes(selectedUnusedBytes)).font(.caption.monospacedDigit()) }
                    Spacer()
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
                StorageRows(count: allUnusedMedia.count + allUnusedCaches.count + allUnusedAssoc.count) { limit in
                    let cacheLimit = max(0, limit - allUnusedMedia.count)
                    let associationLimit = max(0, cacheLimit - allUnusedCaches.count)
                    ForEach(inventory.unusedManagedMedia.prefix(limit)) { item in
                        storageRow(id: item.id, selection: $selectedUnusedMedia, title: item.fileName,
                                   detail: L("孤立本地副本"), bytes: item.byteCount)
                    }
                    ForEach(inventory.unusedCaches.prefix(cacheLimit)) { item in
                        storageRow(id: item.id, selection: $selectedUnusedCaches,
                                   title: item.kind == .audioExtraction ? L("孤立音频提取缓存") : L("孤立转写缓存"),
                                   detail: item.mediaID.uuidString, bytes: item.byteCount)
                    }
                    ForEach(inventory.orphanedAssociations.prefix(associationLimit)) { item in
                        storageRow(id: item.id, selection: $selectedUnusedAssociations, title: item.fileName,
                                   detail: item.isMissingFile ? L("原文件已不存在的关联记录") : L("无任务引用的关联记录"),
                                   bytes: item.byteCount)
                    }
                }
            }
        }
    }

    private func storageRow<ID: Hashable>(id: ID, selection: Binding<Set<ID>>, title: String,
                                          detail: String?, bytes: Int64, references: [StorageTaskReference] = [],
                                          unused: Bool = false, protection: StorageProtectionReason? = nil) -> some View {
        let selected = selection.wrappedValue.contains(id)
        return Button {
            if selected { selection.wrappedValue.remove(id) } else { selection.wrappedValue.insert(id) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(selected ? Color.voxlineAccent : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline.weight(.medium)).lineLimit(1)
                        #if os(macOS)
                        .truncationMode(.middle).help(title)
                        #endif
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    if !references.isEmpty {
                        let names = Set(references.map(\.taskTitle)).sorted().joined(separator: "、")
                        Text(L("关联任务：\(names)")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if unused { Text(L("无任务引用")).font(.caption2).foregroundStyle(.orange) }
                    if let protection {
                        Label(protectionLabel(protection), systemImage: "lock.fill").font(.caption2).foregroundStyle(.orange)
                    }
                }
                Spacer()
                Text(formatBytes(bytes)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
            }
            .padding(12)
            #if os(macOS)
            .background(Color.secondary.opacity(0.06), in: .rect(cornerRadius: 10))
            #else
            .nativeControlSurface(cornerRadius: 10)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(protection != nil)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(selected ? L("取消选择") : L("选择"))
    }

    // MARK: - Read-Only Categories

    private func readOnlyCategoriesSection(_ inventory: LocalStorageInventory) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("其他类别")).font(.headline)
            VStack(spacing: 8) {
                let models = HStack {
                    Label(L("语音识别模型"), systemImage: "cpu").font(.subheadline)
                    Spacer(minLength: 4)
                    Text(formatBytes(inventory.modelBytes)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                    #if os(macOS)
                    if let onOpenModels {
                        Button(L("管理模型"), action: onOpenModels).buttonStyle(.bordered).controlSize(.small)
                    }
                    #else
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                    #endif
                }
                #if os(iOS)
                NavigationLink { ModelManagementView() } label: {
                    models.padding(12).nativeControlSurface(cornerRadius: 10).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(L("管理模型"))
                #else
                models.padding(12).settingsGroup()
                #endif

                HStack {
                    Label(L("任务与字幕文档"), systemImage: "doc.text").font(.subheadline)
                    Spacer()
                    Text(formatBytes(inventory.taskDocumentsBytes)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                    Text(L("只读")).font(.caption2).foregroundStyle(.secondary).fixedSize()
                }
                .padding(12).settingsGroup(iOSCornerRadius: 10)
            }
        }
    }

    // MARK: - Remove Managed Media Confirmation Sheet

    private var removeMediaConfirmSheet: some View {
        let selectedEntries = (inventory?.managedMedia ?? []).filter { selectedMediaURLs.contains($0.id) }
        let mediaBytes = selectedEntries.reduce(0) { $0 + $1.byteCount }
        let tasks = Dictionary(grouping: selectedEntries.flatMap(\.references), by: \.taskID)
            .compactMap { $0.value.first }.sorted { $0.taskTitle.localizedStandardCompare($1.taskTitle) == .orderedAscending }
        let relatedCacheBytes = inventory?.relatedCaches(removing: selectedMediaURLs).reduce(Int64(0)) { $0 + $1.byteCount } ?? 0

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

                    if !tasks.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L("受影响的任务（\(tasks.count)）")).font(.caption.bold()).foregroundStyle(.secondary)
                            ForEach(tasks, id: \.taskID) { task in
                                Text("• \(task.taskTitle)").font(.caption)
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
                let targets = Dictionary(uniqueKeysWithValues: selectedEntries.map { ($0.id, $0.referencedTaskIDs) })
                clean { [alsoClearCachesOnMediaRemoval] in
                    try await manager.removeManagedMedia(expectedTaskIDsByContainer: targets, alsoClearCaches: alsoClearCachesOnMediaRemoval)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
    }

    // MARK: - Actions

    private func clean(_ action: @escaping @MainActor () async throws -> StorageCleanupOutcome) {
        isCleaning = true
        lastOutcome = nil
        Task {
            defer { isCleaning = false }
            do {
                lastOutcome = try await action()
                scanID = UUID()
            } catch {
                scanError = error.localizedDescription
            }
        }
    }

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
        if sortBySize { return filtered }
        return filtered.sorted { lhs, rhs in
            return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
        }
    }

    private var selectedMediaBytes: Int64 {
        (inventory?.managedMedia ?? []).lazy.filter { selectedMediaURLs.contains($0.id) }.reduce(0) { $0 + $1.byteCount }
    }

    private var selectedCacheBytes: Int64 {
        (inventory?.processingCaches ?? []).lazy.filter { selectedCacheIDs.contains($0.id) }.reduce(0) { $0 + $1.byteCount }
    }

    private var selectedUnusedCount: Int {
        selectedUnusedMedia.count + selectedUnusedCaches.count + selectedUnusedAssociations.count
    }

    private var selectedUnusedBytes: Int64 {
        guard let inventory else { return 0 }
        let media = inventory.unusedManagedMedia.lazy.filter { selectedUnusedMedia.contains($0.id) }.reduce(0) { $0 + $1.byteCount }
        let caches = inventory.unusedCaches.lazy.filter { selectedUnusedCaches.contains($0.id) }.reduce(0) { $0 + $1.byteCount }
        let assocs = inventory.orphanedAssociations.lazy.filter { selectedUnusedAssociations.contains($0.id) }.reduce(0) { $0 + $1.byteCount }
        return media + caches + assocs
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14).settingsGroup(iOSCornerRadius: 10)
    }

    private func protectionLabel(_ reason: StorageProtectionReason) -> String {
        switch reason {
        case .inUse: L("正在使用中（播放、导出、下载或导入草稿）")
        case .queuedOrRunning: L("任务正在队列中运行或排队")
        case .syncUploading: L("正在同步上传至 iCloud")
        case .incompleteTranscription: L("任务转写尚未完成，仍依赖此原件")
        case .incompleteScan: L("任务或媒体关联扫描不完整")
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}

private struct StorageGroup<Content: View>: View {
    let title: String
    let count: Int
    let size: String?
    @ViewBuilder let content: () -> Content
    @State private var expanded = false

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            Button { expanded.toggle() } label: {
                HStack {
                    Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                        .font(.caption.bold()).foregroundStyle(.secondary).frame(width: 10)
                    header
                }
                .padding(12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityRepresentation {
                DisclosureGroup(isExpanded: $expanded) { EmptyView() } label: { header }
            }
            if expanded { content().padding([.horizontal, .bottom], 12) }
        }
        .settingsGroup()
        #else
        DisclosureGroup(isExpanded: $expanded) {
            if expanded { content().padding(.top, 8) }
        } label: { header }
        .padding(12)
        .settingsGroup()
        #endif
    }

    private var header: some View {
        HStack {
            Text(title).font(.headline).foregroundStyle(Color.primary)
            if size != nil {
                Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(Color.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12), in: .capsule).fixedSize()
            }
            Spacer(minLength: 4)
            if let size {
                Text(size).monospacedDigit().foregroundStyle(Color.secondary).fixedSize()
            } else {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        }
        .font(.subheadline)
    }
}

private struct StorageRows<Rows: View>: View {
    let count: Int
    @ViewBuilder let rows: (Int) -> Rows
    @State private var limit = 20

    var body: some View {
        LazyVStack(spacing: 8) {
            rows(limit)
            if count > limit {
                Button(L("显示更多（剩余 \(count - limit) 项）")) { limit += 20 }
                    .buttonStyle(.borderless).padding(.vertical, 6)
            }
        }
        .onChange(of: count) { limit = 20 }
    }
}
