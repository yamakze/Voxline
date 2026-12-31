import Speech
import SwiftUI
import VoxlineMedia

@available(iOS 26, *)
struct AppleSpeechSettings: View {
    @Bindable var session: TaskConfigurationSession
    @State private var status: AssetInventory.Status?
    @State private var failure: String?
    @State private var download = false

    var body: some View {
        LanguagePicker(title: L("原文语言"), selection: $session.speechLanguage,
                       identifiers: session.speechLanguages, prompt: L("请选择原文语言"))
            .disabled(download)
            .task(id: session.speechLanguage) { await checkAssets(install: false) }
            .task(id: download) {
                if download {
                    await checkAssets(install: true)
                    download = false
                }
            }
        if !session.speechLanguage.isEmpty { languagePack }
    }

    @ViewBuilder
    private var languagePack: some View {
        LabeledContent(L("语言包")) {
            if session.speechLanguageUnavailable || status == .unsupported {
                Text(AppleSpeechError.unavailable.localizedDescription).foregroundStyle(.secondary)
            } else if session.speechAssetsReady {
                ResourceStatus.ready
            } else if download || status == .downloading {
                ResourceStatus.progress(L("下载中…"))
            } else if status == .supported || failure != nil {
                ResourceStatus.download(retry: failure != nil) { download = true }
            } else {
                ResourceStatus.progress(L("检查中…"))
            }
        }
        if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
    }

    private func checkAssets(install: Bool) async {
        let language = session.speechLanguage
        session.speechAssetsReady = false
        failure = nil
        status = nil
        guard !language.isEmpty else { return }
        do {
            let module = try await AppleSpeechProvider.transcriber(for: language)
            try Task.checkCancellation()
            if install, let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                try await request.downloadAndInstall()
            }
            repeat {
                let current = await AssetInventory.status(forModules: [module])
                try Task.checkCancellation()
                status = current
                session.speechAssetsReady = current == .installed
                if current != .downloading { break }
                try await Task.sleep(for: .seconds(1))
            } while true
        } catch AppleSpeechError.unavailable {
            if !Task.isCancelled { status = .unsupported }
        } catch {
            guard !Task.isCancelled else { return }
            status = nil
            failure = error.localizedDescription
        }
    }
}
