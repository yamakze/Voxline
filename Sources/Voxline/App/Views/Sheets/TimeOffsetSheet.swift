import SwiftUI
import VoxlineCore

public struct TimeOffsetSheet: View {
    let cues: [SubtitleCue]
    let mediaDurationMilliseconds: Int64?
    let onCommit: ([SubtitleCue], [SubtitleCue]) throws -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var calibration = false
    @State private var points: [String]
    @State private var offsetText = "0.000"
    @State private var validationError: String?
    @State private var saveError: String?
    @State private var hasChanges = false
    @State private var shiftedCues: [SubtitleCue] = []

    public init(cues: [SubtitleCue], mediaDurationMilliseconds: Int64? = nil,
                onCommit: @escaping ([SubtitleCue], [SubtitleCue]) throws -> Void) {
        self.cues = cues
        let first = String(Double(cues.first?.startMilliseconds ?? 0) / 1000)
        let last = String(Double(cues.last?.endMilliseconds ?? 0) / 1000)
        _points = State(initialValue: [first, first, last, last])
        self.mediaDurationMilliseconds = mediaDurationMilliseconds
        self.onCommit = onCommit
    }

    public var body: some View {
        ModalSheetScaffold(title: L("整体时间偏移"), icon: "clock.arrow.2.circlepath", width: 480) {
            VStack {
                Picker(L("时间校准"), selection: $calibration) {
                    Text(L("整体时间偏移")).tag(false)
                    Text(L("双点校准")).tag(true)
                }.pickerStyle(.segmented).padding(.horizontal).padding(.top)
                if calibration {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(L("依次输入两组递增的字幕时间与视频时间（秒）。")).font(.caption)
                        ForEach([0, 2], id: \.self) { index in
                            HStack {
                                TextField(L("字幕时间"), text: $points[index])
                                Image(systemName: "arrow.right")
                                TextField(L("视频时间"), text: $points[index + 1])
                            }.textFieldStyle(.roundedBorder)
                        }
                        feedbackView
                    }.padding()
                } else { contentView }
            }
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
            Button(calibration ? L("应用校准") : L("应用偏移"), action: applyOffset)
                .buttonStyle(.borderedProminent)
                .disabled(!hasChanges || validationError != nil)
                .keyboardShortcut(.defaultAction)
        }
        .onChange(of: points) { _, _ in validateOffset() }
        .onChange(of: calibration) { _, _ in validateOffset() }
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
            if calibration, let last = cues.last, let end = shiftedCues.last {
                Text(String(format: L("末条字幕结束时间将从 %@ 调整为 %@"),
                            TimecodeFormatter.formatTimestamp(milliseconds: last.endMilliseconds),
                            TimecodeFormatter.formatTimestamp(milliseconds: end.endMilliseconds)))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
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
            func parse(_ text: String) throws -> Int64 {
                guard let seconds = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    throw SubtitleTimeOffsetError.invalidOffset
                }
                return try SubtitleTimeOffset.milliseconds(from: seconds)
            }
            if calibration {
                let times = try points.map(parse)
                guard times[0] < times[2], times[1] < times[3] else { throw SubtitleTimeOffsetError.invalidOffset }
                shiftedCues = try SubtitleTimeOffset.calibrated(cues, source: times[0]...times[2], target: times[1]...times[3],
                                                               withinDuration: mediaDurationMilliseconds)
            } else {
                shiftedCues = try SubtitleTimeOffset.shifted(cues, by: parse(offsetText), withinDuration: mediaDurationMilliseconds)
            }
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
