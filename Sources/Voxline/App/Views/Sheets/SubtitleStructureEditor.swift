import SwiftUI
import VoxlineCore

private struct StructureSheetShell<FormBody: View>: View {
    let icon: String
    let title: String
    let width: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let saveDisabled: Bool
    let errorMessage: String?
    let onSave: () -> Void
    @ViewBuilder let formBody: () -> FormBody
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ModalSheetScaffold(title: title, icon: icon, width: width, minHeight: minHeight, maxHeight: maxHeight) {
            VStack(spacing: 0) {
                Form { formBody() }.formStyle(.grouped)
                if let errorMessage {
                    InlineBanner(errorMessage, tone: .error, icon: "exclamationmark.circle")
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                }
            }
        } footerLeading: {
            #if os(iOS)
            Button(L("取消")) { dismiss() }
            #endif
        } footerTrailing: {
            #if os(macOS)
            Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
            #endif
            Button(L("保存"), action: onSave)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(saveDisabled)
        }
    }
}

private struct SecondsFieldRow: View {
    let title: String
    @Binding var text: String
    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                TextField("", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospacedDigit())
                    .frame(width: 90)
                Text(L("秒")).foregroundStyle(.secondary)
            }
        }
    }
}

private struct LabeledTextArea: View {
    let title: String
    @Binding var text: String
    var minHeight: CGFloat = 56
    var maxHeight: CGFloat = 110
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .frame(minHeight: minHeight, maxHeight: maxHeight)
                .padding(4)
                .background(Color.voxlineTextBackground, in: .rect(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.18), lineWidth: 1))
        }
    }
}

private func parseStartEndMilliseconds(startText: String, endText: String) throws -> (Int64, Int64) {
    guard let startSec = Double(startText.trimmingCharacters(in: .whitespacesAndNewlines)),
          let endSec = Double(endText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
        throw StructureValidationError(L("请输入有效的起止时间。"))
    }
    guard startSec >= 0 else { throw StructureValidationError(L("开始时间必须大于或等于 0 秒。")) }
    guard endSec > startSec else { throw StructureValidationError(L("结束时间必须大于开始时间。")) }
    return (try SubtitleTimeOffset.milliseconds(from: startSec), try SubtitleTimeOffset.milliseconds(from: endSec))
}

private struct StructureValidationError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - 1. 添加单句字幕
struct InsertSubtitleSheet: View {
    let onSave: (SubtitleCue) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var startText: String
    @State private var endText: String
    @State private var sourceText = ""
    @State private var translationText = ""
    @State private var errorMessage: String?

    init(initialStartSeconds: Double, onSave: @escaping (SubtitleCue) throws -> Void) {
        self.onSave = onSave
        let start = max(0, initialStartSeconds)
        _startText = State(initialValue: String(format: "%.3f", start))
        _endText = State(initialValue: String(format: "%.3f", start + 3.0))
    }

    var body: some View {
        StructureSheetShell(
            icon: "plus.bubble", title: L("添加字幕"), width: 480, minHeight: 440, maxHeight: 560,
            saveDisabled: sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            errorMessage: errorMessage, onSave: save
        ) {
            Section(L("时间轴")) {
                SecondsFieldRow(title: L("开始时间"), text: $startText)
                SecondsFieldRow(title: L("结束时间"), text: $endText)
            }
            Section(L("字幕内容")) {
                LabeledTextArea(title: L("原文内容"), text: $sourceText)
                LabeledTextArea(title: L("译文内容（选填）"), text: $translationText)
            }
        }
    }

    private func save() {
        do {
            let (startMs, endMs) = try parseStartEndMilliseconds(startText: startText, endText: endText)
            let trimmedSource = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSource.isEmpty else { throw StructureValidationError(L("原文内容不能为空。")) }
            var cue = try SubtitleCue(id: UUID(), startMilliseconds: startMs, endMilliseconds: endMs, sourceText: trimmedSource)
            let trimmedTrans = translationText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedTrans.isEmpty { cue.translation = .succeeded(text: trimmedTrans, sourceRevision: cue.sourceRevision) }
            try onSave(cue)
            dismiss()
        } catch { errorMessage = error.localizedDescription }
    }
}

// MARK: - 2. 逐条校时表单
struct AdjustTimingSheet: View {
    let cue: SubtitleCue
    let onSave: (Int64, Int64) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var startText: String
    @State private var endText: String
    @State private var errorMessage: String?

    init(cue: SubtitleCue, onSave: @escaping (Int64, Int64) throws -> Void) {
        self.cue = cue
        self.onSave = onSave
        _startText = State(initialValue: String(format: "%.3f", Double(cue.startMilliseconds) / 1000.0))
        _endText = State(initialValue: String(format: "%.3f", Double(cue.endMilliseconds) / 1000.0))
    }

    var body: some View {
        StructureSheetShell(
            icon: "clock", title: L("调整时间"), width: 460, minHeight: 360, maxHeight: 480,
            saveDisabled: false, errorMessage: errorMessage, onSave: save
        ) {
            Section(L("当前字幕")) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(cue.sourceText).font(.body)
                    if case .succeeded(let trans, _) = cue.translation {
                        Text(trans).font(.callout).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }
            Section(L("时间轴")) {
                SecondsFieldRow(title: L("开始时间"), text: $startText)
                SecondsFieldRow(title: L("结束时间"), text: $endText)
            }
        }
    }

    private func save() {
        do {
            let (startMs, endMs) = try parseStartEndMilliseconds(startText: startText, endText: endText)
            try onSave(startMs, endMs)
            dismiss()
        } catch { errorMessage = error.localizedDescription }
    }
}

// MARK: - 3. 拆分字幕表单
struct SplitSubtitleSheet: View {
    let cue: SubtitleCue
    let onSave: (Int64, String, String, String, String) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var splitSecondsText: String
    @State private var firstSource: String
    @State private var secondSource: String
    @State private var firstTranslation: String
    @State private var secondTranslation: String
    @State private var errorMessage: String?

    init(cue: SubtitleCue, onSave: @escaping (Int64, String, String, String, String) throws -> Void) {
        self.cue = cue
        self.onSave = onSave
        _splitSecondsText = State(initialValue: String(format: "%.3f", Double(cue.startMilliseconds + cue.endMilliseconds) / 2000.0))
        let (s1, s2) = Self.splitTextAtMidpoint(cue.sourceText)
        _firstSource = State(initialValue: s1)
        _secondSource = State(initialValue: s2)
        if case .succeeded(let trans, _) = cue.translation {
            let (t1, t2) = Self.splitTextAtMidpoint(trans)
            _firstTranslation = State(initialValue: t1)
            _secondTranslation = State(initialValue: t2)
        } else {
            _firstTranslation = State(initialValue: "")
            _secondTranslation = State(initialValue: "")
        }
    }

    var body: some View {
        StructureSheetShell(
            icon: "scissors", title: L("拆分字幕"), width: 500, minHeight: 520, maxHeight: 680,
            saveDisabled: firstSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || secondSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            errorMessage: errorMessage, onSave: save
        ) {
            Section(L("拆分时间点")) {
                SecondsFieldRow(title: L("时间点"), text: $splitSecondsText)
                let startStr = TimecodeFormatter.formatTimestamp(milliseconds: cue.startMilliseconds)
                let endStr = TimecodeFormatter.formatTimestamp(milliseconds: cue.endMilliseconds)
                Text(String(format: L("原时间：%@ – %@"), locale: .current, startStr, endStr))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Section(L("前半句")) {
                LabeledTextArea(title: L("前半句原文"), text: $firstSource, minHeight: 48, maxHeight: 85)
                if cue.hasTranslation { LabeledTextArea(title: L("前半句译文"), text: $firstTranslation, minHeight: 48, maxHeight: 85) }
            }
            Section(L("后半句")) {
                LabeledTextArea(title: L("后半句原文"), text: $secondSource, minHeight: 48, maxHeight: 85)
                if cue.hasTranslation { LabeledTextArea(title: L("后半句译文"), text: $secondTranslation, minHeight: 48, maxHeight: 85) }
            }
        }
    }

    private func save() {
        do {
            guard let splitSec = Double(splitSecondsText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw StructureValidationError(L("请输入有效的拆分时间点。"))
            }
            let atMs = try SubtitleTimeOffset.milliseconds(from: splitSec)
            guard atMs > cue.startMilliseconds, atMs < cue.endMilliseconds else {
                throw StructureValidationError(L("拆分时间点必须在原字幕起止时间之间。"))
            }
            let s1 = firstSource.trimmingCharacters(in: .whitespacesAndNewlines)
            let s2 = secondSource.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s1.isEmpty, !s2.isEmpty else { throw StructureValidationError(L("拆分后的两段原文均不能为空。")) }
            try onSave(atMs, s1, s2, firstTranslation.trimmingCharacters(in: .whitespacesAndNewlines),
                       secondTranslation.trimmingCharacters(in: .whitespacesAndNewlines))
            dismiss()
        } catch { errorMessage = error.localizedDescription }
    }

    static func splitTextAtMidpoint(_ text: String) -> (String, String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", "") }
        let count = trimmed.count
        if count == 1 { return (trimmed, "") }
        let separators = Set<Character>(["，", "。", "！", "？", ",", ".", "!", "?", " ", "、", "；", ";"])
        var bestIndex: String.Index?
        var minDistance = count
        for (offset, char) in trimmed.enumerated() where separators.contains(char) {
            let dist = abs(offset + 1 - count / 2)
            if dist < minDistance {
                minDistance = dist
                bestIndex = trimmed.index(trimmed.startIndex, offsetBy: offset + 1)
            }
        }
        let splitAt = bestIndex ?? trimmed.index(trimmed.startIndex, offsetBy: max(1, count / 2))
        let first = String(trimmed[..<splitAt]).trimmingCharacters(in: .whitespacesAndNewlines)
        let second = String(trimmed[splitAt...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !first.isEmpty, !second.isEmpty else {
            let idx = trimmed.index(trimmed.startIndex, offsetBy: max(1, count / 2))
            return (String(trimmed[..<idx]), String(trimmed[idx...]))
        }
        return (first, second)
    }
}

// MARK: - 4. 合并相邻字幕表单
struct MergeSubtitlesSheet: View {
    let cues: [SubtitleCue]
    let onSave: (String, String) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var mergedSource: String
    @State private var mergedTranslation: String
    @State private var errorMessage: String?

    init(cues: [SubtitleCue], onSave: @escaping (String, String) throws -> Void) {
        self.cues = cues
        self.onSave = onSave
        _mergedSource = State(initialValue: cues.map(\.sourceText).joined(separator: " "))
        let translations = cues.compactMap { cue -> String? in
            if case .succeeded(let t, _) = cue.translation, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return t }
            return nil
        }
        _mergedTranslation = State(initialValue: translations.count == cues.count ? translations.joined(separator: " ") : "")
    }

    var body: some View {
        StructureSheetShell(
            icon: "arrow.triangle.merge", title: L("合并字幕"), width: 480, minHeight: 440, maxHeight: 560,
            saveDisabled: mergedSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            errorMessage: errorMessage, onSave: save
        ) {
            Section(L("合并范围")) {
                if let first = cues.first, let last = cues.last {
                    LabeledContent(L("起止时间")) {
                        Text("\(TimecodeFormatter.formatTimestamp(milliseconds: first.startMilliseconds)) – \(TimecodeFormatter.formatTimestamp(milliseconds: last.endMilliseconds))")
                            .font(.body.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                LabeledContent(L("合并条数")) {
                    Text(L("\(cues.count) 句")).foregroundStyle(.secondary)
                }
            }
            Section(L("合并后内容")) {
                LabeledTextArea(title: L("合并后原文"), text: $mergedSource)
                LabeledTextArea(title: L("合并后译文（选填）"), text: $mergedTranslation)
            }
        }
    }

    private func save() {
        let trimmedSource = mergedSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSource.isEmpty else { errorMessage = L("原文内容不能为空。"); return }
        do {
            try onSave(trimmedSource, mergedTranslation.trimmingCharacters(in: .whitespacesAndNewlines))
            dismiss()
        } catch { errorMessage = error.localizedDescription }
    }
}
