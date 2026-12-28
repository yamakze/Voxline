import SwiftUI
import VoxlineCore
import VoxlineMedia
#if os(macOS)
import AppKit
#endif

struct MediaURLImportSheet: View {
    let onImport: ([MediaImportSource]) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var store = MediaResolverStore.shared
    @State private var urlText = ""
    @State private var selectedResolverID: String?
    @State private var preferAudioOnly = false
    @State private var isResolving = false
    @State private var isDownloading = false
    @State private var downloadStatusText: String?
    @State private var downloadProgress: Double?
    @State private var errorMessage: String?
    @State private var showResolverSettings = false

    @State private var resolved: ResolvedMediaCollection?
    @State private var selectedItemIDs: Set<UUID> = []
    @State private var selectedStreamIDs: [UUID: UUID] = [:]
    @State private var selectedSubtitleIDs: [UUID: UUID] = [:]
    @State private var activeTask: Task<Void, Never>?

    private let materializer = RemoteMediaMaterializer.shared

    var body: some View {
        ModalSheetScaffold(title: L("从链接导入"), icon: "link.badge.plus", width: 640, minHeight: 460, maxHeight: 620) {
            #if os(iOS)
            importForm
            #else
            VStack(spacing: 0) {
                if let errorMessage = errorMessage ?? store.errorMessage {
                    InlineBanner(errorMessage, tone: .error, icon: "exclamationmark.circle")
                        .padding(.horizontal, 16).padding(.top, 8)
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        TextField(L("输入视频、音频或播客链接"), text: $urlText)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { startResolve() }
                            .disabled(isResolving || isDownloading)
                        Button(L("粘贴")) { pasteURL() }
                            .buttonStyle(.bordered).controlSize(.small)
                            .disabled(isResolving || isDownloading)
                        resolveButton
                            .buttonStyle(.borderedProminent).controlSize(.small)
                    }

                    HStack(spacing: 12) {
                        resolverPicker
                            .frame(maxWidth: 220)
                            .disabled(isResolving || isDownloading)

                        Toggle(L("优先下载音频"), isOn: $preferAudioOnly)
                            .toggleStyle(.checkbox)
                            .disabled(isResolving || isDownloading)

                        Spacer()

                        Button { showResolverSettings = true } label: {
                            Label(L("管理解析器"), systemImage: "puzzlepiece.extension")
                        }
                        .buttonStyle(.borderless).font(.caption)
                        .disabled(isResolving || isDownloading)
                    }
                }
                .padding(16)
                .background(Color.voxlineControlBackground)
                Divider()

                contentArea
            }
            #endif
        } footerLeading: {
            #if os(iOS)
            cancelButton
            #else
            if isDownloading {
                HStack(spacing: 8) {
                    if let progress = downloadProgress {
                        ProgressView(value: progress).frame(width: 110)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(downloadStatusText ?? L("正在下载媒体…")).font(.caption).foregroundStyle(.secondary)
                }
            } else if let resolved {
                Text(L("匹配解析器：\(resolved.resolverName)")).font(.caption).foregroundStyle(.secondary)
            }
            #endif
        } footerTrailing: {
            #if os(macOS)
            cancelButton
            downloadButton.buttonStyle(.borderedProminent)
            #else
            resolveButton
            #endif
        }
        .sheet(isPresented: $showResolverSettings) {
            NavigationStack {
                MediaResolversSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(L("完成")) { showResolverSettings = false }
                        }
                    }
            }
            #if os(macOS)
            .frame(minWidth: 600, minHeight: 460)
            #endif
        }
        .task { await store.load() }
        .onChange(of: urlText) { if !isDownloading { clearResults() } }
        .onChange(of: selectedResolverID) { if !isDownloading { clearResults() } }
        .onChange(of: preferAudioOnly) { _, audioOnly in
            guard !isDownloading, let resolved else { return }
            if audioOnly {
                if resolved.items.allSatisfy({ $0.streams.contains(where: { $0.kind == .audio }) }) {
                    for item in resolved.items {
                        if let audio = item.streams.first(where: { $0.kind == .audio }) {
                            selectedStreamIDs[item.id] = audio.id
                        }
                    }
                } else {
                    clearResults()
                }
            } else if resolved.items.allSatisfy({ $0.streams.contains(where: { $0.kind == .video }) }) {
                for item in resolved.items {
                    if let video = item.streams.first(where: { $0.kind == .video }) {
                        selectedStreamIDs[item.id] = video.id
                    }
                }
            } else {
                clearResults()
            }
        }
        .onChange(of: store.resolvers) { previous, current in
            guard !isDownloading else { return }
            if let selectedResolverID, !current.contains(where: { $0.id == selectedResolverID && $0.isEnabled }) {
                self.selectedResolverID = nil
            }
            if let resolved, let original = previous.first(where: { $0.id == resolved.resolverID }),
               !current.contains(original) {
                clearResults()
            }
        }
        .onDisappear { activeTask?.cancel() }
    }

    private var resolverPicker: some View {
        Picker(L("解析器"), selection: $selectedResolverID) {
            Text(L("自动匹配")).tag(nil as String?)
            ForEach(store.resolvers.filter(\.isEnabled)) { resolver in
                Text(resolver.manifest.name).tag(Optional(resolver.id))
            }
        }
    }

    private var resolveButton: some View {
        Button(resolved == nil ? L("解析") : L("重新解析")) { startResolve() }
            .disabled(isResolving || isDownloading || urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var cancelButton: some View {
        Button(L("取消"), role: .cancel) {
            activeTask?.cancel()
            dismiss()
        }
    }

    private var downloadButton: some View {
        Button(L("下载并导入")) { startDownload() }
            .disabled(isResolving || isDownloading || selectedItemIDs.isEmpty)
    }

    #if os(iOS)
    @FocusState private var editingURL: Bool

    private var importForm: some View {
        Form {
            Section {
                HStack {
                    TextField(L("输入视频、音频或播客链接"), text: $urlText)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($editingURL).submitLabel(.go).onSubmit { startResolve() }
                    PasteButton(payloadType: String.self) { values in
                        if let text = values.first { urlText = text.trimmingCharacters(in: .whitespacesAndNewlines) }
                    }
                    .labelStyle(.iconOnly)
                }
            } header: {
                Text(L("媒体链接"))
            } footer: {
                if resolved == nil {
                    Text(L("支持音视频直链、播客 RSS 和哔哩哔哩链接。解析后可选择要下载的内容。"))
                }
            }
            .disabled(isResolving || isDownloading)
            Section {
                Toggle(L("优先下载音频"), isOn: $preferAudioOnly)
                DisclosureGroup(L("高级选项")) {
                    resolverPicker
                    Button { showResolverSettings = true } label: {
                        Label(L("管理解析器"), systemImage: "puzzlepiece.extension")
                    }
                }
            }
            .disabled(isResolving || isDownloading)
            if let message = errorMessage ?? store.errorMessage {
                InlineBanner(message, tone: .error, icon: "exclamationmark.circle")
            }
            if isResolving {
                ProgressView(L("正在解析媒体链接…"))
            } else if let resolved {
                Section {
                    resolvedItems(resolved)
                } header: {
                    Text(L("匹配解析器：\(resolved.resolverName)"))
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            if resolved != nil {
                VStack(spacing: 8) {
                    if isDownloading {
                        Text(downloadStatusText ?? L("正在下载媒体…")).font(.subheadline).lineLimit(2)
                        ProgressView(value: downloadProgress)
                    } else {
                        downloadButton.buttonStyle(.borderedProminent).controlSize(.large)
                    }
                }
                .frame(maxWidth: .infinity).padding().background(.bar)
            }
        }
    }
    #else
    @ViewBuilder
    private var contentArea: some View {
        if isResolving {
            VStack(spacing: 10) {
                ProgressView()
                Text(L("正在解析媒体链接…")).font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let resolved {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    resolvedItems(resolved)
                }
                .padding(14)
            }
        } else {
            VStack(spacing: 10) {
                IconBadge(systemName: "link", tint: .secondary, size: 48, cornerRadius: 12)
                Text(L("支持媒体直链、播客 RSS、Bilibili 及自定义解析器"))
                    .font(.subheadline.weight(.medium))
                Text(L("媒体将下载到本机后加入任务，便于离线转写、校对与字幕导出。"))
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    #endif

    @ViewBuilder
    private func resolvedItems(_ resolved: ResolvedMediaCollection) -> some View {
        if resolved.items.count > 1 {
            HStack {
                Text(resolved.title ?? L("解析结果")).font(.subheadline.weight(.semibold))
                Spacer()
                Button(selectedItemIDs.count == resolved.items.count ? L("取消全选") : L("全选")) {
                    if selectedItemIDs.count == resolved.items.count {
                        selectedItemIDs.removeAll()
                    } else {
                        selectedItemIDs = Set(resolved.items.map(\.id))
                    }
                }
                .buttonStyle(.borderless).font(.caption)
                .disabled(isDownloading)
            }
            .padding(.horizontal, 4)
        }

        ForEach(resolved.items) { item in
            itemRow(item)
        }
    }

    private func itemRow(_ item: ResolvedMediaItem) -> some View {
        let isSelected = selectedItemIDs.contains(item.id)
        let activeStreamID = selectedStreamIDs[item.id] ?? item.streams.first?.id
        let activeStream = item.streams.first { $0.id == activeStreamID } ?? item.streams.first
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                if isSelected { selectedItemIDs.remove(item.id) } else { selectedItemIDs.insert(item.id) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                        if let stream = activeStream {
                            HStack(spacing: 6) {
                                Text(stream.kind == .video ? L("视频") : L("音频"))
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(Color.secondary.opacity(0.14), in: .capsule)
                                Text(stream.format.rawValue.uppercased()).font(.caption2.monospaced())
                                if let bytes = stream.byteCount, bytes > 0 {
                                    Text("•").foregroundStyle(.tertiary)
                                    Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                                }
                            }
                            .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .disabled(isDownloading)

            if item.streams.count > 1 {
                Picker(L("媒体格式"), selection: Binding(
                    get: { activeStreamID ?? item.streams[0].id },
                    set: { selectedStreamIDs[item.id] = $0 }
                )) {
                    ForEach(item.streams) { stream in
                        Text(streamLabel(stream)).tag(stream.id)
                    }
                }
                .disabled(isDownloading)
            }

            if !item.subtitles.isEmpty {
                Picker(L("字幕"), selection: Binding<UUID?>(
                    get: { selectedSubtitleIDs[item.id] },
                    set: { selectedSubtitleIDs[item.id] = $0 }
                )) {
                    Text(L("不导入字幕")).tag(nil as UUID?)
                    ForEach(item.subtitles) { subtitle in
                        Text(subtitle.label).tag(Optional(subtitle.id))
                    }
                }
                .disabled(isDownloading)
            }
        }
        #if os(macOS)
        .padding(10)
        .background(Color.voxlineControlBackground, in: .rect(cornerRadius: 8))
        #else
        .pickerStyle(.menu)
        #endif
    }

    private func streamLabel(_ stream: ResolvedMediaStream) -> String {
        if let bytes = stream.byteCount, bytes > 0 {
            return "\(stream.label) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
        }
        return stream.label
    }

    #if os(macOS)
    private func pasteURL() {
        let text = NSPasteboard.general.string(forType: .string)
        if let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            urlText = trimmed
        }
    }
    #endif

    private func clearResults() {
        resolved = nil
        selectedItemIDs.removeAll()
        selectedStreamIDs.removeAll()
        selectedSubtitleIDs.removeAll()
        errorMessage = nil
    }

    private func startResolve() {
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isResolving, !isDownloading, !trimmed.isEmpty else { return }
        #if os(iOS)
        editingURL = false
        #endif
        guard let url = URL(string: trimmed) else {
            errorMessage = MediaResolverError.invalidURL.localizedDescription
            return
        }
        activeTask?.cancel()
        clearResults()
        isResolving = true
        activeTask = Task {
            defer { isResolving = false; activeTask = nil }
            do {
                await store.load()
                let candidates = store.resolvers
                let collection = try await store.resolve(
                    url: url, preferAudioOnly: preferAudioOnly, resolverID: selectedResolverID
                )
                try Task.checkCancellation()
                guard let original = candidates.first(where: { $0.id == collection.resolverID }),
                      store.resolvers.contains(original) else {
                    errorMessage = L("解析器已更改，请重新解析。")
                    return
                }
                resolved = collection
                for item in collection.items {
                    if preferAudioOnly, let audio = item.streams.first(where: { $0.kind == .audio }) {
                        selectedStreamIDs[item.id] = audio.id
                    } else if let first = item.streams.first {
                        selectedStreamIDs[item.id] = first.id
                    }
                    if let firstSub = item.subtitles.first {
                        selectedSubtitleIDs[item.id] = firstSub.id
                    }
                }
                if let first = collection.items.first {
                    selectedItemIDs = [first.id]
                }
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func startDownload() {
        guard let resolved else { return }
        let chosen = resolved.items.filter { selectedItemIDs.contains($0.id) }
        guard !chosen.isEmpty else { return }
        activeTask?.cancel()
        errorMessage = nil
        isDownloading = true
        downloadProgress = nil
        activeTask = Task {
            defer { isDownloading = false; downloadProgress = nil; downloadStatusText = nil; activeTask = nil }
            do {
                let selections = try chosen.map { item -> RemoteMediaMaterializer.Selection in
                    guard let stream = item.streams.first(where: { $0.id == selectedStreamIDs[item.id] }) else {
                        throw MediaResolverError.emptyResult
                    }
                    return (item.title, stream, item.subtitles.first { $0.id == selectedSubtitleIDs[item.id] })
                }
                let resolverID = resolved.resolverID
                var fractions = Array(repeating: 0.0, count: chosen.count)
                let sources = try await materializer.materialize(selections, subtitleTransformer: { subtitle in
                    try await store.resolveSubtitle(subtitle, resolverID: resolverID)
                }) { index, fraction in
                    Task { @MainActor in
                        guard isDownloading else { return }
                        if let fraction { fractions[index] = max(fractions[index], fraction) }
                        let completed = fractions.count { $0 == 1 }
                        downloadStatusText = chosen.count == 1 ? chosen[0].title : L("已下载 \(completed)/\(chosen.count) 项")
                        let total = fractions.reduce(0, +)
                        downloadProgress = total > 0 ? total / Double(chosen.count) : nil
                    }
                }
                guard !Task.isCancelled else {
                    ManagedMediaStore.shared.discard(sources.map(\.url))
                    return
                }
                onImport(sources)
                dismiss()
            } catch is CancellationError { return }
            catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
