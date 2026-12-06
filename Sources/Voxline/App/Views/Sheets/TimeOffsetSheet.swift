import SwiftUI
import VoxlineCore

public struct TimeOffsetSheet: View {
    let cues: [SubtitleCue]
    let mediaDurationMilliseconds: Int64?
    let onCommit: ([SubtitleCue], [SubtitleCue]) throws -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var offsetText = "0.000"
    @State private var validationError: String?
    @State private var saveError: String?
    @State private var hasChanges = false
    @State private var shiftedCues: [SubtitleCue] = []

    public init(cues: [SubtitleCue], mediaDurationMilliseconds: Int64? = nil,
                onCommit: @escaping ([SubtitleCue], [SubtitleCue]) throws -> Void) {
        self.cues = cues
        self.mediaDurationMilliseconds = mediaDurationMilliseconds
        self.onCommit = onCommit
    }

    public var body: some View {
        ModalSheetScaffold(title: L("整体时间偏移"), icon: "clock.arrow.2.circlepath", width: 480) {
            contentView
        } footerLeading: {
            #if os(iOS)
            Button(L("取消")) { dismiss() }
            #else
            Text(String(format: L("共 %lld 条字幕"), locale: .current, Int64(cues.count)))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            #endif
        } footerTrailing: {
            #if os(macOS)
            Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
            #endif
            Button(L("应用偏移"), action: applyOffset)
                .buttonStyle(.borderedProminent)
                .disabled(!hasChanges || validationError != nil)
                .keyboardShortcut(.defaultAction)
        }
        .onChange(of: offsetText) { _, _ in validateOffset() }
        .onChange(of: cues) { _, _ in validateOffset() }
        .onAppear { validateOffset() }
    }

    @ViewBuilder
    private var contentView: some View {
        let presets = HStack(spacing: 6) {
            ForEach([-1.0, -0.2, 0.2, 1.0], id: \.self) { delta in
                Button(String(format: "%+.1fs", delta)) { adjustOffset(by: delta) }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)

        #if os(macOS)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text(L("偏移量："))
                TextField("0.000", text: $offsetText).textFieldStyle(.roundedBorder).font(.body.monospacedDigit()).frame(width: 90)
                Text(L("秒")).foregroundStyle(.secondary)
                Spacer(minLength: 12)
                presets
            }
            feedbackView
        }
        .padding(20)
        #else
        Form {
            Section(String(format: L("共 %lld 条字幕"), locale: .current, Int64(cues.count))) {
                HStack(spacing: 8) {
                    Text(L("偏移量："))
                    TextField("0.000", text: $offsetText).keyboardType(.numbersAndPunctuation).font(.body.monospacedDigit())
                    Text(L("秒")).foregroundStyle(.secondary)
                }
                presets
            }
            if saveError != nil || validationError != nil || hasChanges {
                Section { feedbackView }
            }
        }
        #endif
    }

    @ViewBuilder
    private var feedbackView: some View {
        if let saveError { Text(saveError).font(.callout).foregroundStyle(.red) }
        if let validationError {
            Text(validationError).font(.callout).foregroundStyle(.red)
        } else if hasChanges, let first = cues.first, let shifted = shiftedCues.first {
            let origStr = TimecodeFormatter.formatTimestamp(milliseconds: first.startMilliseconds)
            let newStr = TimecodeFormatter.formatTimestamp(milliseconds: shifted.startMilliseconds)
            Text(String(format: L("首条字幕将从 %@ 调整为 %@"), locale: .current, origStr, newStr))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private func adjustOffset(by delta: Double) {
        guard let seconds = Double(offsetText.trimmingCharacters(in: .whitespacesAndNewlines)), seconds.isFinite else {
            validationError = SubtitleTimeOffsetError.invalidOffset.localizedDescription
            return
        }
        offsetText = String(format: "%.3f", seconds + delta)
    }

    private func validateOffset() {
        do {
            guard let seconds = Double(offsetText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw SubtitleTimeOffsetError.invalidOffset
            }
            let milliseconds = try SubtitleTimeOffset.milliseconds(from: seconds)
            shiftedCues = try SubtitleTimeOffset.shifted(cues, by: milliseconds, withinDuration: mediaDurationMilliseconds)
            hasChanges = shiftedCues != cues
            validationError = nil
        } catch {
            shiftedCues = []
            hasChanges = false
            validationError = error.localizedDescription
        }
    }

    private func applyOffset() {
        validateOffset()
        guard validationError == nil else { return }
        do {
            try onCommit(shiftedCues, cues)
            dismiss()
        } catch { saveError = error.localizedDescription }
    }
}
