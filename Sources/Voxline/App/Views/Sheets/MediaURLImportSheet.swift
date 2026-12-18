import SwiftUI
import VoxlineCore
import VoxlineMedia
#if os(macOS)
import AppKit
#else
import UIKit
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
            VStack(spacing: 0) {
                if let errorMessage = errorMessage ?? store.errorMessage {
                    InlineBanner(errorMessage, tone: .error, icon: "exclamationmark.circle")
                        .padding(.horizontal, 16).padding(.top, 8)
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        TextField(L("输入视频、音频或播客链接"), text: $urlText)
                            .textFieldStyle(.roundedBorder)
                            #if os(iOS)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            #endif
                            .onSubmit { startResolve() }
                            .disabled(isResolving || isDownloading)
                        Button(L("粘贴")) { pasteURL() }
                            .buttonStyle(.bordered).controlSize(.small)
                            .disabled(isResolving || isDownloading)
                        Button(isResolving ? L("解析中…") : L("解析")) { startResolve() }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                            .disabled(isResolving || isDownloading || urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    HStack(spacing: 12) {
                        Picker(L("解析器"), selection: $selectedResolverID) {
                            Text(L("自动匹配")).tag(nil as String?)
                            ForEach(store.resolvers.filter(\.isEnabled)) { resolver in
                                Text(resolver.manifest.name).tag(Optional(resolver.id))
                            }
                        }
                        .frame(maxWidth: 220)
                        .disabled(isResolving || isDownloading)

                        Toggle(L("优先仅音频"), isOn: $preferAudioOnly)
                            .toggleStyleCheckboxIfMac()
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
        } footerLeading: {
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
        } footerTrailing: {
            Button(L("取消")) {
                activeTask?.cancel()
                dismiss()
            }
            Button(L("下载并导入")) { startDownload() }
                .buttonStyle(.borderedProminent)
                .disabled(isResolving || isDownloading || selectedItemIDs.isEmpty)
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
        .onChange(of: store.resolvers) {
            guard !isDownloading, !isResolving, let resolved else { return }
            if !store.resolvers.contains(where: { $0.id == resolved.resolverID && $0.isEnabled }) {
                clearResults()
            }
        }
        .onDisappear { activeTask?.cancel() }
    }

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
                VStack(alignment: .leading, spacing: 10) {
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

    private func itemRow(_ item: ResolvedMediaItem) -> some View {
        let isSelected = selectedItemIDs.contains(item.id)
        let activeStreamID = selectedStreamIDs[item.id] ?? item.streams.first?.id
        let activeStream = item.streams.first { $0.id == activeStreamID } ?? item.streams.first
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    if isSelected { selectedItemIDs.remove(item.id) } else { selectedItemIDs.insert(item.id) }
                } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .disabled(isDownloading)

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                    if let stream = activeStream {
                        HStack(spacing: 6) {
                            Text(stream.kind == .video ? L("视频") : L("音频"))
                                .font(.system(size: 10, weight: .bold))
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

            if item.streams.count > 1 {
                Picker(L("流选择"), selection: Binding(
                    get: { activeStreamID ?? item.streams[0].id },
                    set: { selectedStreamIDs[item.id] = $0 }
                )) {
                    ForEach(item.streams) { stream in
                        Text(streamLabel(stream)).tag(stream.id)
                    }
                }
                .controlSize(.small)
                .disabled(isDownloading)
            }

            if !item.subtitles.isEmpty {
                Picker(L("附带字幕"), selection: Binding<UUID?>(
                    get: { selectedSubtitleIDs[item.id] },
                    set: { selectedSubtitleIDs[item.id] = $0 }
                )) {
                    Text(L("不导入字幕")).tag(nil as UUID?)
                    ForEach(item.subtitles) { subtitle in
                        Text(subtitle.label).tag(Optional(subtitle.id))
                    }
                }
                .controlSize(.small)
                .disabled(isDownloading)
            }
        }
        .padding(10)
        .background(Color.voxlineControlBackground, in: .rect(cornerRadius: 8))
    }

    private func streamLabel(_ stream: ResolvedMediaStream) -> String {
        if let bytes = stream.byteCount, bytes > 0 {
            return "\(stream.label) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
        }
        return stream.label
    }

    private func pasteURL() {
        #if os(macOS)
        let text = NSPasteboard.general.string(forType: .string)
        #else
        let text = UIPasteboard.general.string
        #endif
        if let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            urlText = trimmed
        }
    }

    private func clearResults() {
        resolved = nil
        selectedItemIDs.removeAll()
        selectedStreamIDs.removeAll()
        selectedSubtitleIDs.removeAll()
        errorMessage = nil
    }

    private func startResolve() {
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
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
                let collection = try await store.resolve(
                    url: url, preferAudioOnly: preferAudioOnly, resolverID: selectedResolverID
                )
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
                let sources = try await materializer.materialize(selections, subtitleTransformer: { subtitle in
                    try await store.resolveSubtitle(subtitle, resolverID: resolverID)
                }) { index, fraction in
                    Task { @MainActor in
                        downloadStatusText = L("正在下载 \(index + 1)/\(chosen.count)：\(chosen[index].title)")
                        downloadProgress = fraction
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

private extension Toggle {
    @MainActor
    @ViewBuilder
    func toggleStyleCheckboxIfMac() -> some View {
        #if os(macOS)
        self.toggleStyle(.checkbox)
        #else
        self
        #endif
    }
}
