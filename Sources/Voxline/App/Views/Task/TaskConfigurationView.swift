import SwiftUI
#if os(iOS)
import PhotosUI
#endif
import UniformTypeIdentifiers
import VoxlineCore
import VoxlineMedia
import VoxlineTinyASR
import VoxlineTranslation
import VoxlineWhisperKit

public struct TaskConfigurationView: View {
    private let currentTask: () -> ProcessingTask
    let onCommit: (ProcessingTask) throws -> Void
    @State private var session: TaskConfigurationSession
    @Environment(\.dismiss) private var dismiss

    @State private var dropTask: Task<Void, Never>?
    @State private var saveTask: Task<Void, Never>?
    @State private var showMediaImporter = false
    @State private var showURLImporter = false
    @State private var confirmTranslationReplacement = false
    @State private var showModelManager = false
    @State private var showTranslationSettings = false
    @State private var showGlossary = false
    @State private var glossary: [TranslationGlossaryEntry] = []
    @State private var showCloudTranscriptionSettings = false
    @State private var isDropTargeted = false

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var iosActiveTab = 0
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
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

    private var sheetTitle: String { session.originalTask.items.isEmpty ? L("新建任务") : L("编辑任务") }
    private var importingMedia: Bool {
        #if os(iOS)
        photoImportTask != nil || session.isInspecting
        #else
        session.isInspecting
        #endif
    }

    private var saveDisabled: Bool { importingMedia || session.isSaving || session.preflightBlockReason != nil }

    public var body: some View {
        ModalSheetScaffold(title: sheetTitle, icon: "film.stack", width: 900, minHeight: 600, maxHeight: 720) {
            VStack(spacing: 0) {
                if let errorMessage = session.errorMessage {
                    InlineBanner(errorMessage, tone: .error, icon: "exclamationmark.circle")
                        .padding(.horizontal, 16).padding(.vertical, 6)
                }
                #if os(macOS)
                HSplitView {
                    mediaImportPane.frame(minWidth: 420, idealWidth: 460)
                    parametersPane.frame(minWidth: 380, idealWidth: 420)
                }
                #else
                if horizontalSizeClass == .regular {
                    HStack(spacing: 0) {
                        mediaImportPane.frame(minWidth: 320, maxWidth: .infinity)
                        Divider()
                        parametersPane.frame(minWidth: 360, maxWidth: .infinity)
                    }
                } else {
                    let totalCount = session.existingItems.count + session.candidates.count
                    Picker("", selection: $iosActiveTab) {
                        Text(L("媒体 (\(totalCount))")).tag(0)
                        Text(L("处理选项")).tag(1)
                    }
                    .pickerStyle(.segmented).padding(.horizontal, 16).padding(.vertical, 8)
                    Divider()
                    if iosActiveTab == 0 { mediaImportPane } else { parametersPane }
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
            Button(L("保存")) { saveTask = Task { await commitTask() } }
                .bold().disabled(saveDisabled)
            #endif
        }
        .task {
            if #available(iOS 26, *) {
                session.speechLanguages = await AppleSpeechProvider.supportedLanguages
            }
        }
        .sheet(isPresented: $showModelManager) {
            settingsSheet(title: L("模型管理"), onDone: { showModelManager = false }) { ModelManagementView() }
        }
        .sheet(isPresented: $showGlossary) {
            TranslationBriefSheet(initialBrief: glossary.isEmpty ? nil : .init(glossary: glossary), glossaryOnly: true) {
                let terms = $0?.glossary ?? []
                try session.saveCommonGlossary(terms)
                glossary = terms
            }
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
        .sheet(isPresented: $showURLImporter) { MediaURLImportSheet(onImport: session.importMedia) }
        .fileImporter(isPresented: $showMediaImporter, allowedContentTypes: TaskMediaKind.video.contentTypes + TaskMediaKind.audio.contentTypes,
                      allowsMultipleSelection: true) { result in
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
        .onChange(of: session.translates, initial: true) { _, enabled in
            if enabled, session.selectedServiceID == nil { session.selectedServiceID = serviceStore.services.first?.id }
        }
        .onChange(of: session.selectedServiceID) { _, id in
            if let service = serviceStore.services.first(where: { $0.id == id }) {
                session.translationModel = service.modelID
                session.translationBatchSize = service.batchSize
                session.translationSystemPrompt = service.systemPrompt
                session.translationUseJSONObjectFormat = service.useJSONObjectFormat
                session.translationEnableContextBrief = service.enableContextBrief
            }
        }
        .onChange(of: serviceStore.services) { _, services in
            if let service = services.first(where: { $0.id == session.selectedServiceID }) {
                session.translationBatchSize = service.batchSize
                session.translationSystemPrompt = service.systemPrompt
                session.translationUseJSONObjectFormat = service.useJSONObjectFormat
                session.translationEnableContextBrief = service.enableContextBrief
            }
        }
        .onChange(of: session.transcriptionProvider, initial: true) { _, newProvider in
            if newProvider == .openAICompatible, session.selectedCloudServiceID == nil {
                session.selectedCloudServiceID = cloudStore.services.first?.id
            } else if newProvider == .tinyASR {
                Task { await session.tinyASR.refresh() }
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

    }

    private func cancelAndDismiss() {
        session.cancelImport(); saveTask?.cancel(); dismiss()
    }

    // MARK: - Media Import Pane
    private var mediaImportPane: some View {
        let totalCount = session.existingItems.count + session.candidates.count
        return VStack(spacing: 0) {
            HStack {
                Text(L("媒体列表")).font(.subheadline.bold())
                if totalCount > 0 { Text("(\(totalCount))").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                #if os(iOS)
                if totalCount > 0 {
                    Menu {
                        mediaSourceButtons
                    } label: { Label(L("添加媒体"), systemImage: "plus") }
                    .buttonStyle(.bordered).controlSize(.small).disabled(importingMedia)
                }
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

                    ForEach(session.existingItems) { item in
                        HStack(spacing: 10) {
                            Image(systemName: item.kind == .video ? "film" : "waveform")
                                .font(.title3).foregroundStyle(item.kind == .video ? .blue : .purple)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title).font(.system(size: 13, weight: .semibold))
                                Text(item.media == nil ? L("未关联") : item.status.label).font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            mediaControls(item, in: $session.existingItems) { session.existingItems.removeAll { $0.id == item.id } }
                        }
                        .padding(10).background(Color.voxlineControlBackground, in: .rect(cornerRadius: 8))
                    }
                    ForEach($session.candidates) { candidate in candidateCard(candidate) }

                    #if os(iOS)
                    if photoImportTask != nil {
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

    private func mediaControls<Item: Identifiable>(_ item: Item, in items: Binding<[Item]>, remove: @escaping () -> Void) -> some View {
        func move(_ offset: Int) {
            guard let index = items.wrappedValue.firstIndex(where: { $0.id == item.id }),
                  items.wrappedValue.indices.contains(index + offset) else { return }
            items.wrappedValue.swapAt(index, index + offset)
        }
        return HStack(spacing: 8) {
            Button { move(-1) } label: { Image(systemName: "arrow.up") }.disabled(items.wrappedValue.first?.id == item.id)
            Button { move(1) } label: { Image(systemName: "arrow.down") }.disabled(items.wrappedValue.last?.id == item.id)
            Button(action: remove) { Image(systemName: "trash").foregroundStyle(.red) }
        }.buttonStyle(.plain)
    }

    private func candidateCard(_ candidate: Binding<TaskConfigurationSession.ImportCandidate>) -> some View {
        let cand = candidate.wrappedValue
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                IconBadge(systemName: cand.kind == .video ? "film" : "waveform", tint: cand.kind == .video ? .blue : .purple, size: 40, cornerRadius: 6)
                VStack(alignment: .leading, spacing: 3) {
                    Text(cand.displayTitle ?? cand.url.lastPathComponent).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if let inspection = cand.inspection {
                        HStack(spacing: 6) {
                            Text(cand.kind == .video ? L("视频") : L("音频"))
                                .attributeBadge()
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
                mediaControls(cand, in: $session.candidates) { session.removeCandidate(cand) }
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
    private var parametersPane: some View {
        let needsSpeech = session.requiresSpeechRecognition
        let pack = needsSpeech && session.transcriptionProvider == .tinyASR ? TinyASRPack.pack(for: session.tinyLanguage) : nil
        return Form {
            Section(L("基本信息")) {
                TextField(L("任务名称"), text: $session.draftTitle, prompt: Text(L("输入任务名称")))
            }
            Section {
                if !needsSpeech {
                    Label(L("原文字幕已就绪"), systemImage: "checkmark").foregroundStyle(StatusSignalKind.ready.tintColor)
                } else {
                    Picker(L("转写方式"), selection: $session.transcriptionProvider) {
                        Text(L("WhisperKit")).tag(TranscriptionSettings.Provider.whisperKit)
                        Text(verbatim: "TinyASR").tag(TranscriptionSettings.Provider.tinyASR)
                        if !session.speechLanguages.isEmpty || session.transcriptionProvider == .appleSpeech {
                            Text(L("Apple")).tag(TranscriptionSettings.Provider.appleSpeech)
                                .disabled(session.speechLanguages.isEmpty)
                        }
                        Text(L("OpenAI")).tag(TranscriptionSettings.Provider.openAICompatible)
                    }
                    if session.transcriptionProvider == .tinyASR {
                        LanguagePicker(title: L("原文语言"), selection: $session.tinyLanguage,
                                       identifiers: TinyASRPack.allLanguages, prompt: L("请选择原文语言"))
                        if let pack {
                            let manager = session.tinyASR
                            LabeledContent(L("语言包")) {
                                manager.resourceStatus(for: pack)
                            }
                            if let failure = manager.packFailure, failure.id == pack.id {
                                Text(failure.message).font(.caption).foregroundStyle(.red)
                            }
                        }
                    } else if session.transcriptionProvider == .appleSpeech {
                        if #available(iOS 26, *) {
                            AppleSpeechSettings(session: session)
                        } else {
                            Text(AppleSpeechError.unavailable.localizedDescription)
                        }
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
                                let proto = session.frozenCloud?.protocolKind ?? session.cloudService?.protocolKind ?? .audioTranscriptions
                                LanguagePicker(title: L("语言代码"), selection: $session.languageCode, identifiers: proto.languageIdentifiers)
                            }
                        }
                        TextField(L("热词与语境提示"), text: $session.transcriptionPrompt,
                                  prompt: Text(L("选填：人名、术语或简繁样例")), axis: .vertical)
                            .lineLimit(1...3)
                    }
                }
            } header: {
                HStack {
                    Text(L("语音转写"))
                    Spacer()
                    if needsSpeech {
                        switch session.transcriptionProvider {
                        case .tinyASR, .whisperKit:
                            Button(L("管理模型")) { showModelManager = true }.foregroundStyle(.tint)
                        case .openAICompatible where !cloudStore.services.isEmpty:
                            Button(L("管理服务")) { showCloudTranscriptionSettings = true }.foregroundStyle(.tint)
                        default: EmptyView()
                        }
                    }
                }.buttonStyle(.borderless).textCase(nil)
            } footer: {
                if let pack, pack.languages.count > 1 {
                    let languages = pack.languages.map(LanguagePicker.name).formatted(.list(type: .and))
                    Text(L("\(languages)共用此语言包。"))
                }
            }
            Section {
                Toggle(L("启用字幕翻译"), isOn: $session.translates)
                if session.translates {
                    Picker(L("翻译服务"), selection: $session.translationEngine) {
                        Text(L("OpenAI 接口")).tag(TaskConfigurationSession.TranslationEngineChoice.api)
                        Text(L("Apple 翻译")).tag(TaskConfigurationSession.TranslationEngineChoice.apple)
                    }
                    if session.translationEngine == .apple {
                        AppleTranslationLanguageSettings(source: $session.appleSourceLanguage, target: $session.targetLanguage, batchSize: $session.appleBatchSize)
                    } else {
                        apiTranslationParameters
                    }
                }
            } header: {
                HStack {
                    Text(L("字幕翻译"))
                    if session.translates && session.translationEngine == .api && !serviceStore.services.isEmpty {
                        Spacer()
                        Button(L("管理服务")) { showTranslationSettings = true }.buttonStyle(.borderless).foregroundStyle(.tint)
                    }
                }.textCase(nil)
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
        let id = session.modelID
        let selected = ModelManager.availableModels.first { $0.id == id }
        if let selected {
            LabeledContent(L("模型文件")) { modelManager.resourceStatus(for: selected) }
        }
        if let reason = modelManager.status(for: id).failureReason { Text(reason).font(.caption).foregroundStyle(.red) }
        if let selected, selected.exceedsRecommendedDeviceMemory {
            Label(L("当前设备内存较小，加载此模型可能闪退，建议使用 Small 或 Base。"), systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private func servicePicker<Service: ServiceDisplay>(_ title: String, services: [Service], selection: Binding<UUID?>,
                                                        settings: Binding<Bool>) -> some View {
        if services.isEmpty {
            LabeledContent(title) {
                Button(L("添加服务…")) { settings.wrappedValue = true }.buttonStyle(.borderless).foregroundStyle(.tint)
            }
        } else {
            Picker(title, selection: selection) {
                Text(L("请选择服务")).tag(nil as UUID?)
                ForEach(services) { Text($0.name).tag(Optional($0.id)) }
            }
        }
    }

    @ViewBuilder
    private var cloudTranscriptionParameters: some View {
        servicePicker(L("转写服务"), services: cloudStore.services, selection: $session.selectedCloudServiceID,
                      settings: $showCloudTranscriptionSettings)
        let service = session.cloudService
        let original = session.originalTask.parameters.transcription
        let frozen = session.frozenCloud
        if let service {
            LabeledContent(L("API 地址")) {
                Text((frozen?.baseURL ?? service.baseURL).absoluteString).foregroundStyle(.secondary).lineLimit(1)
            }.font(.caption)
        }
        LabeledContent(L("服务模型")) {
            Text(frozen == nil ? service?.modelID ?? L("未选择") : original.modelID).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var apiTranslationParameters: some View {
        servicePicker(L("服务提供商"), services: serviceStore.services, selection: $session.selectedServiceID,
                      settings: $showTranslationSettings)
        TextField(L("模型"), text: $session.translationModel, prompt: Text(L("例如 gpt-4o-mini")))
        LanguagePicker(title: L("目标语言"), selection: $session.targetLanguage)
        LabeledContent(L("常用术语")) {
            HStack(spacing: 8) {
                if !glossary.isEmpty {
                    Text(L("\(glossary.count) 条术语"))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                Button(L("编辑…")) {
                    do {
                        glossary = try session.commonGlossary()
                        showGlossary = true
                    } catch { session.errorMessage = error.localizedDescription }
                }
            }
        }
        .task(id: "\(session.targetLanguage):\(CommonGlossaryStore.shared.sync.revision)") {
            do { glossary = try session.commonGlossary() }
            catch {
                glossary = []
                session.errorMessage = error.localizedDescription
            }
        }
        TranslationOptions(prompt: $session.translationSystemPrompt,
                           useJSONObjectFormat: $session.translationUseJSONObjectFormat,
                           enableContextBrief: $session.translationEnableContextBrief) {
            TextField("", value: $session.translationBatchSize, format: .number)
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
        photoImportTask = Task { @MainActor in
            defer { photoImportTask = nil }
            let (sources, errors) = await IOSPhotoVideoLoader.importVideos(from: items)
            if Task.isCancelled {
                ManagedMediaStore.shared.discard(sources.map(\.url))
                return
            }
            if !sources.isEmpty { session.importMedia(sources) }
            if !errors.isEmpty { session.errorMessage = errors.joined(separator: "\n") }
        }
    }
    #endif

    #if os(iOS)
    @ViewBuilder
    private var mediaSourceButtons: some View {
        Button { showMediaImporter = true } label: { Label(L("选择文件"), systemImage: "folder") }
        Button { showPhotoPicker = true } label: { Label(L("从相册选择视频"), systemImage: "photo.on.rectangle") }
        Button { showURLImporter = true } label: { Label(L("从链接导入"), systemImage: "link.badge.plus") }
    }
    #endif

    private var emptyMediaDropZone: some View {
        VStack(spacing: 14) {
            IconBadge(systemName: isDropTargeted ? "arrow.down.circle.fill" : "waveform.badge.plus",
                      tint: isDropTargeted ? .accentColor : .secondary, size: 58, cornerRadius: 16)
            #if os(iOS)
            Text(L("添加音频或视频")).font(.headline)
            VStack(alignment: .leading, spacing: 0) {
                mediaSourceButtons.frame(minHeight: 44)
            }
            #else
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
            #endif
        }
        .disabled(importingMedia)
        .padding(.vertical, 36).padding(.horizontal, 20).frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(isDropTargeted ? Color.accentColor.opacity(0.06) : Color.secondary.opacity(0.02)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(
            isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.24),
            style: StrokeStyle(lineWidth: isDropTargeted ? 2.0 : 1.2, dash: isDropTargeted ? [] : [6, 4])
        ))
        .contentShape(Rectangle())
        .animation(.easeInOut(duration: 0.2), value: isDropTargeted)
        .padding(14)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handleDroppedProviders)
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
