#if os(iOS)
import Speech
import SwiftUI
import VoxlineMedia

@available(iOS 26, *)
struct AppleSpeechSettings: View {
    @Bindable var session: TaskConfigurationSession
    let languages: [String]
    @State private var status: AssetInventory.Status?
    @State private var failure: String?
    @State private var download = false

    var body: some View {
        Picker(L("原文语言"), selection: $session.speechLanguage) {
            Text(L("请选择原文语言")).tag("")
            if !session.speechLanguage.isEmpty && !languages.contains(session.speechLanguage) {
                Text(session.speechLanguage).tag(session.speechLanguage)
            }
            ForEach(languages.sorted { LanguagePicker.name($0).localizedStandardCompare(LanguagePicker.name($1)) == .orderedAscending }, id: \.self) {
                Text(LanguagePicker.name($0)).tag($0)
            }
        }
        .disabled(download)
        LabeledContent(L("语言资源")) {
            if languages.isEmpty || status == .unsupported ||
                (!session.speechLanguage.isEmpty && !languages.contains(session.speechLanguage)) {
                Text(AppleSpeechError.unavailable.localizedDescription)
            } else if session.speechLanguage.isEmpty {
                Text(L("请选择原文语言"))
            } else if session.speechAssetsReady {
                Text(L("已就绪")).foregroundStyle(.green)
            } else if download || status == .downloading {
                ProgressView()
                Text(L("下载中…"))
            } else if status == .supported || failure != nil {
                Text(L("未下载"))
                Button(L("下载")) { download = true }.buttonStyle(.borderless)
            } else {
                Text(L("检查中…"))
            }
        }
        .task(id: session.speechLanguage) { await checkAssets(install: false) }
        .task(id: download) {
            if download {
                await checkAssets(install: true)
                download = false
            }
        }
        if let failure { Text(failure).foregroundStyle(.red) }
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
#endif
