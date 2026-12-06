import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import VoxlineCore
import VoxlineMedia

#if os(iOS)
struct IOSMediaAssociationCandidate: Identifiable {
    let id = UUID()
    let url: URL
    let item: TaskMediaItem
}

struct IOSMediaAssociationSheet: View {
    let candidate: IOSMediaAssociationCandidate
    let onCommit: (TaskMediaItem) throws -> Void

    var body: some View {
        MediaRelinkSheet(item: candidate.item, initialURL: candidate.url) { updated, _ in
            try onCommit(updated)
        }
    }
}
#endif

public struct MediaRelinkSheet: View {
    let item: TaskMediaItem
    let initialURL: URL?
    let onCommit: (TaskMediaItem, TaskMediaItem) throws -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var showMediaImporter = false
    @State private var isInspecting = false
    @State private var inspection: MediaInspection?
    @State private var activeURL: URL?
    @State private var accessStarted = false
    @State private var selectedAudioTrackID: Int32?
    @State private var errorMessage: String?
    @State private var canRetryInspection = false
    @State private var isCommitting = false
    @State private var inspectionRequestID = UUID()

    public init(item: TaskMediaItem, initialURL: URL? = nil, onCommit: @escaping (TaskMediaItem, TaskMediaItem) throws -> Void) {
        self.item = item
        self.initialURL = initialURL
        self.onCommit = onCommit
        _activeURL = State(initialValue: initialURL)
    }

    private var allowedContentTypes: [UTType] {
        item.kind == .video
            ? [.mpeg4Movie, .quickTimeMovie, UTType(importedAs: "com.apple.m4v-video")]
            : [.mpeg4Audio, .mp3, .wav]
    }

    public var body: some View {
        ModalSheetScaffold(
            title: L(initialURL == nil ? "重新关联本地媒体" : "关联媒体"),
            icon: "link",
            width: 560
        ) {
            bodyContent
        } footerLeading: {
            #if os(iOS)
            Button(L("取消")) { dismiss() }.disabled(isCommitting)
            #endif
        } footerTrailing: {
            #if os(macOS)
            Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
            #endif
            Button(L(initialURL == nil ? "确认关联" : "关联"), action: commitAssociation)
                .buttonStyle(.borderedProminent)
                .disabled(inspection == nil || selectedAudioTrackID == nil || isCommitting || isInspecting)
                .keyboardShortcut(.defaultAction)
        }
        .fileImporter(isPresented: $showMediaImporter, allowedContentTypes: allowedContentTypes) { result in
            switch result {
            case .success(let url):
                releaseScopedAccess()
                activeURL = url
                inspection = nil
                selectedAudioTrackID = nil
                errorMessage = nil
                inspectionRequestID = UUID()
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .task(id: inspectionRequestID) {
            guard let url = activeURL else { return }
            await inspectFile(at: url)
        }
        .onDisappear { releaseScopedAccess() }
        #if os(iOS)
        .interactiveDismissDisabled(isCommitting)
        #endif
    }

    @ViewBuilder
    private var bodyContent: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 14) {
            if let media = item.media {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("已记录媒体：\(media.fileName)")).font(.headline)
                    Text(String(format: L("时长 %.3f 秒"), locale: .current, Double(media.durationMilliseconds) / 1000.0))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Button(L("选择本地文件…")) { showMediaImporter = true }.disabled(isInspecting || isCommitting)
            if isInspecting {
                HStack { ProgressView().controlSize(.small); Text(L("检查媒体…")).font(.caption).foregroundStyle(.secondary) }
            }
            if let inspection {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("所选文件：\(inspection.url.lastPathComponent)")).font(.headline)
                    Text(String(format: L("时长 %.3f 秒 · 大小 %.1f MB"), locale: .current, Double(inspection.durationMilliseconds) / 1000.0, Double(inspection.byteCount) / 1_048_576))
                        .font(.caption).foregroundStyle(.secondary)
                    audioTrackPicker(for: inspection)
                }
            }
            if let errorMessage {
                Text(errorMessage).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .padding(20)
        #else
        Form {
            Section(L("所选媒体")) {
                if let activeURL { Text(activeURL.lastPathComponent) }
                if let inspection {
                    LabeledContent(L("时长"), value: L("\((Double(inspection.durationMilliseconds) / 1000).formatted(.number.precision(.fractionLength(1)))) 秒"))
                    audioTrackPicker(for: inspection)
                } else if isInspecting {
                    ProgressView(L("检查媒体…"))
                }
                Button(L("重新选择…")) { showMediaImporter = true }.disabled(isInspecting || isCommitting)
            }
            if let errorMessage {
                Section {
                    Text(errorMessage).foregroundStyle(.red)
                    if inspection == nil, canRetryInspection {
                        Button(L("重试检查")) { inspectionRequestID = UUID() }.disabled(isInspecting || isCommitting)
                    }
                }
            }
        }
        #endif
    }

    private func audioTrackPicker(for inspection: MediaInspection) -> some View {
        Picker(L("播放音轨"), selection: $selectedAudioTrackID) {
            Text(L("请选择音轨")).tag(nil as Int32?)
            ForEach(inspection.audioTracks) { track in
                Text(L("音轨 \(track.id) · \(track.language ?? L("未知语言")) · \(track.codecs.joined(separator: ", "))\(track.isDecodable ? "" : L(" (无法解码)"))"))
                    .tag(Optional(track.id))
                    .disabled(!track.isDecodable)
            }
        }
    }

    private func releaseScopedAccess() {
        if accessStarted, let url = activeURL ?? inspection?.url {
            url.stopAccessingSecurityScopedResource()
        }
        accessStarted = false
    }

    private func inspectFile(at url: URL) async {
        isInspecting = true
        errorMessage = nil
        canRetryInspection = false
        defer { isInspecting = false }
        if !accessStarted { accessStarted = url.startAccessingSecurityScopedResource() }
        do {
            let result = try await MediaInspector.shared.inspect(url)
            try Task.checkCancellation()
            guard result.kind == item.kind else {
                releaseScopedAccess()
                errorMessage = L("所选文件格式与媒体类型不一致。")
                return
            }
            inspection = result
            if result.audioTracks.count == 1 {
                selectedAudioTrackID = result.audioTracks[0].id
            } else if let prevID = item.media?.audioTrackID, result.audioTracks.contains(where: { $0.id == prevID && $0.isDecodable }) {
                selectedAudioTrackID = prevID
            } else {
                selectedAudioTrackID = nil
            }
        } catch is CancellationError {
            errorMessage = L("媒体检查已取消。")
            canRetryInspection = true
        } catch {
            errorMessage = error.localizedDescription
            canRetryInspection = Self.isRetryableInspectionError(error)
        }
    }

    private static func isRetryableInspectionError(_ error: Error) -> Bool {
        if let mediaError = error as? MediaAccessError { return mediaError == .fileChanged }
        if let avError = error as? AVError {
            switch avError.code {
            case .fileFormatNotRecognized, .fileFailedToParse, .invalidSourceMedia, .decodeFailed,
                 .decoderNotFound, .undecodableMediaData, .formatUnsupported,
                 .contentIsProtected, .operationNotSupportedForAsset: return false
            default: return true
            }
        }
        return true
    }

    private func commitAssociation() {
        guard let inspection, let trackID = selectedAudioTrackID else { return }
        let original = item
        isCommitting = true
        errorMessage = nil
        Task {
            defer { isCommitting = false }
            let extraAccess = accessStarted ? false : inspection.url.startAccessingSecurityScopedResource()
            defer { if extraAccess { inspection.url.stopAccessingSecurityScopedResource() } }
            do {
                let candidate = try await MediaInspector.shared.confirm(inspection, audioTrackID: trackID)
                let sameContent = original.media.map { candidate.matchesContent(of: $0) } ?? false
                let needsStatusReset: Bool = if case .failed = original.status { true } else { false }
                if sameContent && !needsStatusReset {
                    try await LocalMediaStore.shared.save(mediaID: original.id, identity: original.media ?? candidate, url: inspection.url)
                    try onCommit(original, original)
                    dismiss()
                    return
                }
                var updated = original
                try updated.associateMedia(candidate)
                if needsStatusReset { updated.status = .pending }
                // Commit the validated task change before persisting the local bookmark so a rejected save cannot corrupt the existing bookmark.
                try onCommit(updated, original)
                try await LocalMediaStore.shared.save(mediaID: original.id, identity: candidate, url: inspection.url)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
