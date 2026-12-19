import SwiftUI
#if os(iOS)
import PhotosUI
#endif
import UniformTypeIdentifiers
import VoxlineCore
import VoxlineMedia
import VoxlineTranslation
import VoxlineWhisperKit

public struct TaskConfigurationView: View {
    private let currentTask: () -> ProcessingTask
    let onCommit: (ProcessingTask) throws -> Void
    @State private var session: TaskConfigurationSession
    @Environment(\.dismiss) private var dismiss

    @State private var speechLanguages: [String] = []
    @State private var showAdvancedTranslationOptions = false
    @State private var dropTask: Task<Void, Never>?
    @State private var saveTask: Task<Void, Never>?
    @State private var showMediaImporter = false
    @State private var showURLImporter = false
    @State private var confirmTranslationReplacement = false
    @State private var showModelManager = false
    @State private var showTranslationSettings = false
    @State private var showCloudTranscriptionSettings = false
    @State private var isDropTargeted = false

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var iosActiveTab = 0
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var isImportingPhotos = false
    @State private var photoImportTask: Task<Void, Never>?
    #endif

    private let modelManager = ModelManager.shared
    private var serviceStore: TranslationServiceStore { session.serviceStore }
    private var cloudStore: CloudTranscriptionServiceStore { session.cloudStore }

    public init(task: @escaping () -> ProcessingTask, onCommit: @escaping (ProcessingTask) throws -> Void) {
        currentTask = task
        self.onCommit = onCommit
        _session = State(initialValue: TaskConfigurationSession(task: task()))
    }

    private var sheetTitle: String { session.originalTask.items.isEmpty ? L("新建任务") : L("任务准备") }
    private var saveDisabled: Bool {
        #if os(iOS)
        session.isInspecting || session.isSaving || isImportingPhotos || session.preflightBlockReason != nil
        #else
        session.isInspecting || session.isSaving || session.preflightBlockReason != nil
        #endif
    }

    public var body: some View {
        ModalSheetScaffold(title: sheetTitle, icon: "film.stack", width: 900, minHeight: 600, maxHeight: 720) {
            VStack(spacing: 0) {
                if let errorMessage = session.errorMessage {
                    InlineBanner(errorMessage, tone: .error, icon: "exclamationmark.circle")
                        .padding(.horizontal, 16).padding(.vertical, 6)
                }
                #if os(macOS)
                HSplitView {
                    fcpMediaImportPane.frame(minWidth: 420, idealWidth: 460)
                    pagesParametersPane.frame(minWidth: 380, idealWidth: 420)
                }
                #else
                if horizontalSizeClass == .regular {
                    HStack(spacing: 0) {
                        fcpMediaImportPane.frame(minWidth: 320, maxWidth: .infinity)
                        Divider()
                        pagesParametersPane.frame(minWidth: 360, maxWidth: .infinity)
                    }
                } else {
                    let totalCount = session.existingItems.count + session.candidates.count
                    Picker("", selection: $iosActiveTab) {
                        Text(L("媒体 (\(totalCount))")).tag(0)
                        Text(L("参数")).tag(1)
                    }
                    .pickerStyle(.segmented).padding(.horizontal, 16).padding(.vertical, 8)
                    Divider()
                    if iosActiveTab == 0 { fcpMediaImportPane } else { pagesParametersPane }
                }
                #endif
            }
            .disabled(session.isSaving)
        } footerLeading: {
            #if os(macOS)
            if let blockReason = session.preflightBlockReason {
                Label(blockReason, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
            } else {
                Text(L("共 \(session.validMediaCount) 个媒体文件")).font(.caption).foregroundStyle(.secondary)
            }
            #else
            Button(L("取消")) { cancelAndDismiss() }.disabled(session.isSaving)
            #endif
        } footerTrailing: {
            #if os(macOS)
            Button(L("取消")) { cancelAndDismiss() }.keyboardShortcut(.cancelAction).disabled(session.isSaving)
            Button(session.originalTask.startedAt == nil ? L("保存草稿") : L("保存参数")) { saveTask = Task { await commitTask() } }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(saveDisabled)
            #else
            Button(session.originalTask.startedAt == nil ? L("保存任务") : L("保存参数")) { saveTask = Task { await commitTask() } }
                .bold().disabled(saveDisabled)
            #endif
        }
        #if os(iOS)
        .task {
            if #available(iOS 26, *) { speechLanguages = await AppleSpeechProvider.supportedLanguages }
        }
        #endif
        .sheet(isPresented: $showModelManager) {
            settingsSheet(title: L("模型管理"), onDone: { showModelManager = false }) { ModelManagementView() }
        }
        .sheet(isPresented: $showTranslationSettings) {
            settingsSheet(title: L("翻译服务")) {
                showTranslationSettings = false
                if session.selectedServiceID == nil { session.selectedServiceID = serviceStore.services.first?.id }
            } content: { TranslationServicesSettingsView() }
        }
        .sheet(isPresented: $showCloudTranscriptionSettings) {
            settingsSheet(title: L("云端转写服务")) {
                showCloudTranscriptionSettings = false
                if session.selectedCloudServiceID == nil { session.selectedCloudServiceID = cloudStore.services.first?.id }
            } content: { CloudTranscriptionServicesSettingsView(referencedSettings: session.originalTask.parameters.transcription) }
        }
        .sheet(isPresented: $showURLImporter) {
            MediaURLImportSheet { imported in
                session.importMedia(imported)
            }
        }
        .fileImporter(isPresented: $showMediaImporter, allowedContentTypes: [
            .mpeg4Movie, .quickTimeMovie, UTType(importedAs: "com.apple.m4v-video"), .mpeg4Audio, .mp3, .wav
        ], allowsMultipleSelection: true) { result in
            switch result {
            case .failure(let error): session.errorMessage = error.localizedDescription
            case .success(let urls): session.importMedia(urls.map { MediaImportSource(url: $0) })
            }
        }
        #if os(iOS)
        .photosPicker(isPresented: $showPhotoPicker, selection: $selectedPhotoItems, matching: .videos)
        .onChange(of: selectedPhotoItems) { _, items in
            guard !items.isEmpty else { return }
            selectedPhotoItems = []
            importPhotoItems(items)
        }
        #endif
        .onChange(of: session.translates) { _, enabled in
            if enabled, session.selectedServiceID == nil, let first = serviceStore.services.first {
                session.selectedServiceID = first.id; session.translationModel = first.modelID
            }
        }
        .onChange(of: session.selectedServiceID) { _, id in
            if let service = serviceStore.services.first(where: { $0.id == id }) {
                session.translationModel = service.modelID
                session.translationBatchSize = service.batchSize
                session.translationSystemPrompt = service.systemPrompt
            }
        }
        .onChange(of: serviceStore.services) { _, services in
            if let service = services.first(where: { $0.id == session.selectedServiceID }) {
                session.translationBatchSize = service.batchSize
                session.translationSystemPrompt = service.systemPrompt
            }
        }
        .onChange(of: session.transcriptionProvider) { _, newProvider in
            if newProvider == .openAICompatible, session.selectedCloudServiceID == nil {
                session.selectedCloudServiceID = cloudStore.services.first?.id
            }
        }
        .confirmationDialog(L("更换目标语言？"), isPresented: $confirmTranslationReplacement, titleVisibility: .visible) {
            Button(L("清除现有译文并保存"), role: .destructive) { saveTask = Task { await commitTask(discardingTranslations: true) } }
            Button(L("取消"), role: .cancel) {}
        } message: { Text(L("现有译文将清除。")) }
        .onDisappear {
            dropTask?.cancel(); session.cancelImport(); session.releaseScopedResources(); saveTask?.cancel()
            #if os(iOS)
            photoImportTask?.cancel()
            #endif
        }
        .onAppear {
            if session.translates && session.selectedServiceID == nil { session.selectedServiceID = serviceStore.services.first?.id }
            if session.transcriptionProvider == .openAICompatible && session.selectedCloudServiceID == nil {
                session.selectedCloudServiceID = cloudStore.services.first?.id
            }
        }
    }

    private func cancelAndDismiss() {
        session.cancelImport(); saveTask?.cancel(); dismiss()
    }

    private func settingsSheet<Content: View>(title: String, onDone: @escaping () -> Void, @ViewBuilder content: () -> Content) -> some View {
        NavigationStack {
            content()
                .navigationTitle(title)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L("完成"), action: onDone) } }
        }
    }

    // MARK: - Media Import Pane
    private var fcpMediaImportPane: some View {
        let totalCount = session.existingItems.count + session.candidates.count
        return VStack(spacing: 0) {
            HStack {
                Text(L("媒体列表")).font(.subheadline.bold())
                if totalCount > 0 { Text("(\(totalCount))").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                #if os(iOS)
                Menu {
                    Button { showMediaImporter = true } label: { Label(L("从“文件”选择…"), systemImage: "folder") }
                    Button { showPhotoPicker = true } label: { Label(L("从相册选择视频…"), systemImage: "photo.on.rectangle") }
                    Button { showURLImporter = true } label: { Label(L("从链接导入…"), systemImage: "link.badge.plus") }
                } label: { Label(L("添加…"), systemImage: "plus") }
                    .buttonStyle(.bordered).controlSize(.small).disabled(session.isInspecting || isImportingPhotos)
                #else
                HStack(spacing: 6) {
                    Button { showURLImporter = true } label: { Label(L("从链接…"), systemImage: "link.badge.plus") }
                        .buttonStyle(.bordered).controlSize(.small).disabled(session.isInspecting)
                    Button { showMediaImporter = true } label: { Label(L("添加…"), systemImage: "plus") }
                        .keyboardShortcut("i")
                        .buttonStyle(.bordered).controlSize(.small).disabled(session.isInspecting)
                }
                #endif
            }
            .padding(.horizontal, 16).padding(.vertical, 10).background(Color.voxlineControlBackground)
            Divider()

            ScrollView {
                VStack(spacing: 10) {
                    if session.existingItems.isEmpty && session.candidates.isEmpty { emptyMediaDropZone }

                    ForEach(Array(session.existingItems.enumerated()), id: \.element.id) { index, item in
                        HStack(spacing: 10) {
                            Image(systemName: item.kind == .video ? "film" : "waveform")
                                .font(.title3).foregroundStyle(item.kind == .video ? .blue : .purple)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title).font(.system(size: 13, weight: .semibold))
                                Text(item.media == nil ? L("未关联") : item.status.label).font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            reorderDeleteControls(
                                canMoveUp: index > 0, canMoveDown: index < session.existingItems.count - 1,
                                onUp: { session.existingItems.swapAt(index, index - 1) },
                                onDown: { session.existingItems.swapAt(index, index + 1) },
                                onDelete: { session.existingItems.remove(at: index) }
                            )
                        }
                        .padding(10).background(Color.voxlineControlBackground, in: .rect(cornerRadius: 8))
                    }

                    ForEach(session.candidates) { cand in
                        let index = session.candidates.firstIndex { $0.id == cand.id } ?? 0
                        candidateCard(index: index, candidate: Binding(
                            get: { session.candidates.first { $0.id == cand.id } ?? cand },
                            set: { updated in if let i = session.candidates.firstIndex(where: { $0.id == cand.id }) { session.candidates[i] = updated } }
                        ))
                    }

                    #if os(iOS)
                    if isImportingPhotos {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(L("正在从相册导入视频…")).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 8)
                    }
                    #endif
                    if session.isInspecting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(L("正在读取轨道信息…")).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 8)
                    }
                }
                .padding(12)
            }
        }
        .background(Color.voxlineWindowBackground)
    }

    private func reorderDeleteControls(canMoveUp: Bool, canMoveDown: Bool, onUp: @escaping () -> Void, onDown: @escaping () -> Void, onDelete: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Button(action: onUp) { Image(systemName: "arrow.up") }.buttonStyle(.plain).disabled(!canMoveUp)
            Button(action: onDown) { Image(systemName: "arrow.down") }.buttonStyle(.plain).disabled(!canMoveDown)
            Button(action: onDelete) { Image(systemName: "trash").foregroundStyle(.red) }.buttonStyle(.plain)
        }
    }

    private func candidateCard(index: Int, candidate: Binding<TaskConfigurationSession.ImportCandidate>) -> some View {
        let cand = candidate.wrappedValue
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                IconBadge(systemName: cand.kind == .video ? "film" : "waveform", tint: cand.kind == .video ? .blue : .purple, size: 40, cornerRadius: 6)
                VStack(alignment: .leading, spacing: 3) {
                    Text(cand.displayTitle ?? cand.url.lastPathComponent).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if let inspection = cand.inspection {
                        HStack(spacing: 6) {
                            Text(cand.kind == .video ? L("视频") : L("音频"))
                                .font(.system(size: 10, weight: .bold)).padding(.horizontal, 4).padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.12), in: .capsule)
                            Text(TimecodeFormatter.formatDuration(seconds: Double(inspection.durationMilliseconds) / 1000.0)).font(.caption2.monospacedDigit())
                            Text("•").foregroundStyle(.tertiary)
                            Text(String(format: "%.1f MB", Double(inspection.byteCount) / 1_048_576.0))
                        }
                        .font(.caption2).foregroundStyle(.secondary)
                    } else if let error = cand.error {
                        Text(error).font(.caption2).foregroundStyle(.red)
                    } else {
                        Text(L("解析中…")).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                reorderDeleteControls(
                    canMoveUp: index > 0, canMoveDown: index < session.candidates.count - 1,
                    onUp: { session.candidates.swapAt(index, index - 1) },
                    onDown: { session.candidates.swapAt(index, index + 1) },
                    onDelete: { session.removeCandidate(cand) }
                )
            }
            if let inspection = cand.inspection {
                if inspection.audioTracks.count > 1 {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("选择转写音轨：")).font(.caption2.bold()).foregroundStyle(.secondary)
                        ForEach(inspection.audioTracks) { track in
                            let isSelected = cand.trackID == track.id
                            Button { if track.isDecodable { candidate.trackID.wrappedValue = track.id } } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                                        .font(.caption).foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                                    Text(L("音轨 \(track.id)")).font(.caption.monospacedDigit().bold())
                                    Text(track.language ?? L("未知语言")).font(.caption)
                                    Spacer()
                                    Text(track.isDecodable ? L("可解码") : L("无法解码"))
                                        .font(.caption2).foregroundStyle(track.isDecodable ? Color.secondary : .red)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(isSelected ? Color.accentColor.opacity(0.1) : .clear, in: .rect(cornerRadius: 6))
                            }
                            .buttonStyle(.plain).disabled(!track.isDecodable)
                        }
                    }
                    .padding(8).background(Color.secondary.opacity(0.06), in: .rect(cornerRadius: 6))
                }
                if cand.trackID == nil { Text(L("请选择转写音轨")).font(.caption2).foregroundStyle(.orange) }
            }
        }
        .padding(10).background(Color.voxlineControlBackground, in: .rect(cornerRadius: 8))
    }

    // MARK: - Parameters Form
    private var pagesParametersPane: some View {
        Form {
            Section(L("基本信息")) {
                TextField(L("任务名称"), text: $session.draftTitle, prompt: Text(L("输入任务名称")))
            }
            Section(L("语音转写")) {
                if !session.requiresSpeechRecognition {
                    Label(L("原文字幕已就绪"), systemImage: "checkmark.circle.fill")
                        .font(.subheadline).foregroundStyle(.green, .secondary).padding(.vertical, 4)
                } else {
                    Picker(L("转写方式"), selection: $session.transcriptionProvider) {
                        Text(L("本地 WhisperKit")).tag(TranscriptionSettings.Provider.whisperKit)
                        if !speechLanguages.isEmpty || session.transcriptionProvider == .appleSpeech {
                            Text(L("Apple 转写（本机）")).tag(TranscriptionSettings.Provider.appleSpeech)
                                .disabled(speechLanguages.isEmpty)
                        }
                        Text(L("云端 OpenAI 兼容")).tag(TranscriptionSettings.Provider.openAICompatible)
                    }
                    if session.transcriptionProvider == .appleSpeech {
                        #if os(iOS)
                        if #available(iOS 26, *) {
                            AppleSpeechSettings(session: session, languages: speechLanguages)
                        } else {
                            Text(AppleSpeechError.unavailable.localizedDescription)
                        }
                        #else
                        Text(AppleSpeechError.unavailable.localizedDescription)
                        #endif
                    } else {
                        if session.transcriptionProvider == .whisperKit {
                            whisperKitParameters
                        } else {
                            cloudTranscriptionParameters
                        }
                        Picker(L("原文语言"), selection: $session.languageMode) {
                            Text(L("自动识别")).tag(TranscriptionSettings.LanguageMode.automatic)
                            Text(L("指定语言")).tag(TranscriptionSettings.LanguageMode.specified)
                        }
                        if session.languageMode == .specified {
                            if session.transcriptionProvider == .whisperKit {
                                LanguagePicker(title: L("语言"), selection: $session.languageCode, identifiers: WhisperKitLanguages.codes)
                            } else {
                                let proto = session.selectedCloudServiceID == session.originalTask.parameters.transcription.cloud?.serviceID
                                    ? session.originalTask.parameters.transcription.cloud?.protocolKind ?? .audioTranscriptions
                                    : session.selectedCloudServiceID.flatMap { id in cloudStore.services.first { $0.id == id }?.protocolKind } ?? .audioTranscriptions
                                LanguagePicker(title: L("语言代码"), selection: $session.languageCode, identifiers: proto.languageIdentifiers)
                            }
                        }
                    }
                }
            }
            Section(L("字幕翻译")) {
                Toggle(L("启用字幕翻译"), isOn: $session.translates)
                if session.translates {
                    Picker(L("翻译服务"), selection: $session.translationEngine) {
                        Text(L("OpenAI 接口")).tag(TaskConfigurationSession.TranslationEngineChoice.api)
                        Text(L("Apple Translation (本机)")).tag(TaskConfigurationSession.TranslationEngineChoice.apple)
                    }
                    if session.translationEngine == .apple {
                        AppleTranslationLanguageSettings(source: $session.appleSourceLanguage, target: $session.targetLanguage, batchSize: $session.appleBatchSize)
                    } else {
                        apiTranslationParameters
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var whisperKitParameters: some View {
        Picker(L("转写模型"), selection: $session.modelID) {
            if !ModelManager.availableModels.contains(where: { $0.id == session.modelID }) {
                Text(L("未收录：\(session.modelID)")).tag(session.modelID)
            }
            ForEach(ModelManager.availableModels) { Text($0.name).tag($0.id) }
        }
        HStack {
            HStack(spacing: 5) {
                switch modelManager.status(for: session.modelID) {
                case .ready: Circle().fill(.green).frame(width: 7, height: 7); Text(L("已就绪")).foregroundStyle(.green)
                case .downloading, .checking: ProgressView().controlSize(.mini); Text(L("下载中…")).foregroundStyle(.blue)
                case .notDownloaded, .cancelled:
                    Text(L("未下载")).foregroundStyle(.secondary)
                    Button(L("下载")) { modelManager.download(modelID: session.modelID) }.buttonStyle(.borderless)
                case .failed, .corrupted: Text(L("异常")).foregroundStyle(.red)
                case .cancelling: ProgressView().controlSize(.mini)
                }
            }
            .font(.caption)
            Spacer()
            Button(L("管理模型")) { showModelManager = true }.buttonStyle(.borderless).font(.caption)
        }
        if let selected = ModelManager.availableModels.first(where: { $0.id == session.modelID }),
           selected.exceedsRecommendedDeviceMemory {
            Label(L("当前设备内存较小，加载此模型可能闪退，建议使用 Small 或 Base。"), systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private var cloudTranscriptionParameters: some View {
        if cloudStore.services.isEmpty {
            HStack {
                Text(L("尚未配置云端转写服务")).font(.caption).foregroundStyle(.orange)
                Spacer()
                Button(L("去配置…")) { showCloudTranscriptionSettings = true }.buttonStyle(.bordered).controlSize(.small)
            }
        } else {
            Picker(L("转写服务"), selection: $session.selectedCloudServiceID) {
                Text(L("请选择服务")).tag(nil as UUID?)
                ForEach(cloudStore.services) { Text($0.name).tag(Optional($0.id)) }
            }
            if let serviceID = session.selectedCloudServiceID, let service = cloudStore.services.first(where: { $0.id == serviceID }) {
                LabeledContent(L("API 地址")) {
                    Text((serviceID == session.originalTask.parameters.transcription.cloud?.serviceID
                          ? session.originalTask.parameters.transcription.cloud?.baseURL ?? service.baseURL : service.baseURL).absoluteString)
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                .font(.caption)
            }
        }
        LabeledContent(L("服务模型")) {
            let model = session.selectedCloudServiceID != nil && session.selectedCloudServiceID == session.originalTask.parameters.transcription.cloud?.serviceID
                ? session.originalTask.parameters.transcription.modelID
                : cloudStore.services.first { $0.id == session.selectedCloudServiceID }?.modelID
            Text(model ?? L("未选择")).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var apiTranslationParameters: some View {
        if serviceStore.services.isEmpty {
            HStack {
                Text(L("尚未配置翻译服务")).font(.caption).foregroundStyle(.orange)
                Spacer()
                Button(L("去配置…")) { showTranslationSettings = true }.buttonStyle(.bordered).controlSize(.small)
            }
        } else {
            Picker(L("服务提供商"), selection: $session.selectedServiceID) {
                Text(L("请选择服务")).tag(nil as UUID?)
                ForEach(serviceStore.services) { Text($0.name).tag(Optional($0.id)) }
            }
        }
        TextField(L("模型"), text: $session.translationModel, prompt: Text(L("例如 gpt-4o-mini")))
        LanguagePicker(title: L("目标语言"), selection: $session.targetLanguage)
        DisclosureToggleRow(title: L("高级选项"), isExpanded: $showAdvancedTranslationOptions)
        if showAdvancedTranslationOptions {
            LabeledContent(L("每批字幕数")) {
                TextField("", value: $session.translationBatchSize, format: .number).multilineTextAlignment(.trailing)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
            }
            LabeledContent {
                VStack(alignment: .trailing, spacing: 4) {
                    BorderedTextEditor(text: $session.translationSystemPrompt, minHeight: 75, font: .callout)
                    Button(L("恢复默认")) { session.translationSystemPrompt = TranslationSettings.defaultSystemPrompt }
                        .buttonStyle(.borderless).font(.caption)
                }
            } label: { Text(L("系统提示词")) }
        }
    }

    private func commitTask(discardingTranslations: Bool = false) async {
        do {
            _ = try await session.commit(comparedTo: currentTask, discardingTranslations: discardingTranslations, onCommit: onCommit)
            dismiss()
        } catch TaskValidationError.translationReplacementRequired { confirmTranslationReplacement = true }
        catch { session.errorMessage = error.localizedDescription }
    }

    #if os(iOS)
    private func importPhotoItems(_ items: [PhotosPickerItem]) {
        photoImportTask?.cancel()
        isImportingPhotos = true
        photoImportTask = Task { @MainActor in
            defer { isImportingPhotos = false; photoImportTask = nil }
            let (urls, errors) = await IOSPhotoVideoLoader.importVideos(from: items)
            if Task.isCancelled {
                ManagedMediaStore.shared.discard(urls)
                return
            }
            if !urls.isEmpty {
                session.importMedia(urls.map { MediaImportSource(url: $0, managed: true) })
            }
            if !errors.isEmpty { session.errorMessage = errors.joined(separator: "\n") }
        }
    }
    #endif

    private var emptyMediaDropZone: some View {
        #if os(iOS)
        VStack(spacing: 14) {
            IconBadge(systemName: "waveform.badge.plus", tint: .secondary, size: 58, cornerRadius: 16)
            VStack(spacing: 5) {
                Text(L("拖入音视频文件")).font(.system(size: 14, weight: .semibold))
                Text(L("支持 MP4, MOV, M4V, M4A, MP3, WAV 等格式")).font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            HStack(spacing: 10) {
                Button { showMediaImporter = true } label: { Label(L("选择文件…"), systemImage: "folder") }
                    .buttonStyle(.bordered).controlSize(.small)
                Button { showPhotoPicker = true } label: { Label(L("从相册选择"), systemImage: "photo.on.rectangle") }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                Button { showURLImporter = true } label: { Label(L("从链接导入"), systemImage: "link.badge.plus") }
                    .buttonStyle(.bordered).controlSize(.small)
            }
            .disabled(session.isInspecting || isImportingPhotos)
        }
        .padding(.vertical, 36).padding(.horizontal, 20).frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.secondary.opacity(0.02)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(
            Color.secondary.opacity(0.24), style: StrokeStyle(lineWidth: 1.2, dash: [6, 4])
        ))
        .padding(14)
        #else
        VStack(spacing: 14) {
            IconBadge(systemName: isDropTargeted ? "arrow.down.circle.fill" : "waveform.badge.plus",
                      tint: isDropTargeted ? .accentColor : .secondary, size: 58, cornerRadius: 16)
            VStack(spacing: 5) {
                Text(L("拖入音视频文件")).font(.system(size: 14, weight: .semibold)).foregroundStyle(isDropTargeted ? Color.accentColor : Color.primary)
                Text(L("支持 MP4, MOV, M4V, M4A, MP3, WAV 等格式")).font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            HStack(spacing: 10) {
                Button { showMediaImporter = true } label: { Label(L("选择文件…"), systemImage: "folder") }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                Button { showURLImporter = true } label: { Label(L("从链接导入…"), systemImage: "link.badge.plus") }
                    .buttonStyle(.bordered).controlSize(.small)
            }
            .disabled(session.isInspecting)
        }
        .padding(.vertical, 36).padding(.horizontal, 20).frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(isDropTargeted ? Color.accentColor.opacity(0.06) : Color.secondary.opacity(0.02)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(
            isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.24),
            style: StrokeStyle(lineWidth: isDropTargeted ? 2.0 : 1.2, dash: isDropTargeted ? [] : [6, 4])
        ))
        .contentShape(Rectangle())
        .animation(.easeInOut(duration: 0.2), value: isDropTargeted)
        .padding(14)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { handleDroppedProviders($0) }
        #endif
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        let matching = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        guard !matching.isEmpty else { return false }
        guard dropTask == nil else { session.errorMessage = TaskConfigurationError.importInProgress.localizedDescription; return false }
        dropTask = Task { @MainActor in
            defer { dropTask = nil }
            var urls: [URL] = []
            var failures: [String] = []
            for provider in matching {
                let result: Result<URL, any Error> = await withCheckedContinuation { continuation in
                    _ = provider.loadObject(ofClass: URL.self) { loadedURL, error in
                        if let error { continuation.resume(returning: .failure(error)) }
                        else if let loadedURL { continuation.resume(returning: .success(loadedURL)) }
                        else { continuation.resume(returning: .failure(CocoaError(.fileReadUnknown))) }
                    }
                }
                guard !Task.isCancelled else { return }
                switch result {
                case .success(let url): urls.append(url)
                case .failure(let error): failures.append(error.localizedDescription)
                }
            }
            if !urls.isEmpty { session.importMedia(urls.map { MediaImportSource(url: $0) }) }
            if !failures.isEmpty { session.errorMessage = failures.joined(separator: "\n") }
        }
        return true
    }
}
