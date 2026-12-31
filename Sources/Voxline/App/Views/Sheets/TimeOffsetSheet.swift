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
    @State private var saveError: String?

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
        let preview = Result { try shiftedCues() }
        let shifted: [SubtitleCue] = if case .success(let result) = preview { result } else { [] }
        let changed = !shifted.isEmpty && shifted != cues
        ModalSheetScaffold(title: L("时间校准"), subtitle: String(format: L("共 %lld 条字幕"), Int64(cues.count)),
                           icon: "clock.arrow.2.circlepath", width: 480) {
            VStack(alignment: .leading, spacing: 14) {
                Picker(L("时间校准"), selection: $calibration) {
                    Text(L("整体时间偏移")).tag(false)
                    Text(L("双点校准")).tag(true)
                }.pickerStyle(.segmented)
                if calibration {
                    Text(L("依次输入两组递增的字幕时间与视频时间（秒）。")).font(.caption)
                    ForEach([0, 2], id: \.self) { index in
                        HStack {
                            TextField(L("字幕时间"), text: $points[index])
                            Image(systemName: "arrow.right")
                            TextField(L("视频时间"), text: $points[index + 1])
                        }
                    }
                } else {
                    HStack {
                        Text(L("偏移量："))
                        TextField("0.000", text: $offsetText).frame(width: 90)
                        Text(L("秒")).foregroundStyle(.secondary)
                    }
                    HStack {
                        ForEach([-1.0, -0.2, 0.2, 1.0], id: \.self) { delta in
                            Button(String(format: "%+.1fs", delta)) {
                                if let seconds = Double(offsetText) { offsetText = String(format: "%.3f", seconds + delta) }
                            }
                        }
                    }.buttonStyle(.bordered).controlSize(.small).disabled(Double(offsetText) == nil)
                }
                if let saveError { Text(saveError).foregroundStyle(.red) }
                if case .failure(let error) = preview {
                    Text(error.localizedDescription).foregroundStyle(.red)
                } else if changed, let first = cues.first, let next = shifted.first {
                    Text(String(format: L("首条字幕将从 %@ 调整为 %@"),
                                TimecodeFormatter.formatTimestamp(milliseconds: first.startMilliseconds),
                                TimecodeFormatter.formatTimestamp(milliseconds: next.startMilliseconds)))
                    if calibration, let last = cues.last, let end = shifted.last {
                        Text(String(format: L("末条字幕结束时间将从 %@ 调整为 %@"),
                                    TimecodeFormatter.formatTimestamp(milliseconds: last.endMilliseconds),
                                    TimecodeFormatter.formatTimestamp(milliseconds: end.endMilliseconds)))
                    }
                }
            }.padding(20).textFieldStyle(.roundedBorder).monospacedDigit()
        } footerLeading: {
            Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
        } footerTrailing: {
            Button(calibration ? L("应用校准") : L("应用偏移")) {
                do { try onCommit(preview.get(), cues); dismiss() }
                catch { saveError = error.localizedDescription }
            }.disabled(!changed).keyboardShortcut(.defaultAction)
        }
    }

    private func shiftedCues() throws -> [SubtitleCue] {
        func parse(_ text: String) throws -> Int64 {
            guard let seconds = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw SubtitleTimeOffsetError.invalidOffset
            }
            return try SubtitleTimeOffset.milliseconds(from: seconds)
        }
        if !calibration {
            return try SubtitleTimeOffset.shifted(cues, by: parse(offsetText), withinDuration: mediaDurationMilliseconds)
        }
        let times = try points.map(parse)
        guard times[0] < times[2], times[1] < times[3] else { throw SubtitleTimeOffsetError.invalidOffset }
        return try SubtitleTimeOffset.calibrated(cues, source: times[0]...times[2], target: times[1]...times[3],
                                                withinDuration: mediaDurationMilliseconds)
    }
}
