import SwiftUI
@preconcurrency import Translation
#if os(macOS)
import AppKit
#endif

struct AppleTranslationLanguageSettings: View {
    private struct StatusRequest: Equatable { let source: String; let target: String; let refreshID: UUID }

    @Binding var source: String
    @Binding var target: String
    @Binding var batchSize: Int
    @Environment(\.scenePhase) private var scenePhase
    @State private var refreshID = UUID()
    @State private var languages: [Locale.Language] = []
    @State private var status: LanguageAvailability.Status?
    @State private var statusMessage: String?
    #if os(iOS)
    @State private var configuration: TranslationSession.Configuration?
    @State private var preparation: Task<Void, Never>?
    @State private var preparationID: UUID?
    private var isPreparing: Bool { preparationID != nil }
    #else
    private let isPreparing = false
    #endif
    @State private var isLoadingLanguages = true
    @State private var showAdvanced = false

    var body: some View {
        Group {
            if isLoadingLanguages {
                ProgressView(L("读取系统语言…"))
            } else if languages.isEmpty {
                Text(L("当前系统未提供可用的本机翻译语言。")).foregroundStyle(.secondary)
            } else {
                LanguagePicker(title: L("原文语言"), selection: $source, identifiers: languages.map(\.minimalIdentifier)).disabled(isPreparing)
                LanguagePicker(title: L("目标语言"), selection: $target, identifiers: languages.map(\.minimalIdentifier)).disabled(isPreparing)
                LabeledContent(L("语言状态")) { statusBadge }
                DisclosureToggleRow(title: L("高级选项"), isExpanded: $showAdvanced)
                if showAdvanced {
                    LabeledContent(L("每批字幕数")) {
                        TextField("", value: $batchSize, format: .number).multilineTextAlignment(.trailing)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                            .disabled(isPreparing)
                    }
                }
            }
            if let statusMessage, status != nil { Text(statusMessage).font(.caption).foregroundStyle(.red) }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .active { refreshID = UUID() } }
        #if os(iOS)
        .onDisappear { preparation?.cancel(); configuration = nil; preparationID = nil }
        #endif
        .task {
            #if targetEnvironment(simulator)
            isLoadingLanguages = false
            #else
            let supported = await LanguageAvailability().supportedLanguages.sorted { $0.minimalIdentifier < $1.minimalIdentifier }
            guard !Task.isCancelled else { return }
            languages = supported; isLoadingLanguages = false
            if let c = AppleTranslationCoordinator.matchingLanguage(source, in: supported) { source = c.minimalIdentifier }
            if let c = AppleTranslationCoordinator.matchingLanguage(target, in: supported) { target = c.minimalIdentifier }
            #endif
        }
        #if os(iOS)
        .translationTask(configuration) { session in
            guard let id = preparationID else { return }
            do {
                try await session.prepareTranslation()
                try Task.checkCancellation()
                let (from, to) = try await AppleTranslationCoordinator.languagePair(sourceID: source, targetID: target)
                let installed = await LanguageAvailability().status(from: from, to: to)
                guard preparationID == id, !Task.isCancelled else { return }
                status = installed
                statusMessage = installed == .installed ? nil : L("语言下载尚未完成")
            } catch {
                guard preparationID == id, !Task.isCancelled else { return }
                if !(error is CancellationError) { statusMessage = error.localizedDescription }
            }
            preparation = nil; preparationID = nil
        }
        #endif
        .task(id: StatusRequest(source: source, target: target, refreshID: refreshID)) {
            do {
                let (from, to) = try await AppleTranslationCoordinator.languagePair(sourceID: source, targetID: target)
                let currentStatus = await LanguageAvailability().status(from: from, to: to)
                guard !Task.isCancelled else { return }
                status = currentStatus; statusMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                status = nil; statusMessage = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        HStack(spacing: 8) {
            if isPreparing {
                ProgressView().controlSize(.mini)
                Text(L("正在下载…")).font(.caption).foregroundStyle(.secondary)
                #if os(iOS)
                Button(L("取消")) { preparation?.cancel(); configuration = nil; preparationID = nil }.buttonStyle(.borderless).font(.caption)
                #endif
            } else if let status {
                switch status {
                case .installed:
                    dotLabel(L("已就绪"), color: .green)
                case .supported:
                    Button {
                        #if os(macOS)
                        if !NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension")!) {
                            statusMessage = L("无法打开系统语言设置。")
                        }
                        #else
                        prepareLanguage()
                        #endif
                    } label: { dotLabel(L("需下载"), color: .orange) }
                        .buttonStyle(.plain)
                case .unsupported:
                    dotLabel(L("系统不支持此语言对"), color: .red)
                @unknown default: EmptyView()
                }
            } else if let statusMessage {
                Text(statusMessage).font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.mini)
                Text(L("检查中…")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func dotLabel(_ text: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption).foregroundStyle(color)
        }
    }

    #if os(iOS)
    private func prepareLanguage() {
        let selectedSource = source, selectedTarget = target
        statusMessage = nil; let id = UUID(); preparationID = id
        preparation = Task {
            do {
                let (from, to) = try await AppleTranslationCoordinator.languagePair(sourceID: selectedSource, targetID: selectedTarget)
                try Task.checkCancellation()
                guard preparationID == id else { return }
                if var current = configuration, current.source == from, current.target == to {
                    current.invalidate(); configuration = current
                } else { configuration = TranslationSession.Configuration(source: from, target: to) }
            } catch {
                guard preparationID == id else { return }
                preparationID = nil
                if !(error is CancellationError) { statusMessage = error.localizedDescription }
            }
        }
    }
    #endif
}
