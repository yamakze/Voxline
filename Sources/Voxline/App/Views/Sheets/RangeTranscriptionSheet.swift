import SwiftUI
import VoxlineCore
import VoxlineWorkflow

struct RangeTranscriptionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: TaskMediaItem
    @State private var selected: [SubtitleCue]
    let queue: TaskProcessingQueue
    let taskID: UUID
    let save: (TaskMediaItem, TaskMediaItem) throws -> Void
    @State private var start: String
    @State private var end: String
    @State private var preview: [SubtitleCue] = []
    @State private var operation: Task<Void, Never>?
    @State private var error: String?

    init(item: TaskMediaItem, selected: [SubtitleCue], position: Double, queue: TaskProcessingQueue, taskID: UUID,
         save: @escaping (TaskMediaItem, TaskMediaItem) throws -> Void) {
        _snapshot = State(initialValue: item)
        _selected = State(initialValue: selected)
        self.queue = queue
        self.taskID = taskID
        self.save = save
        let from = selected.first?.startMilliseconds ?? Int64(position * 1000)
        let to = selected.map(\.endMilliseconds).max() ?? min(from + 30000, item.media?.durationMilliseconds ?? from)
        _start = State(initialValue: String(Double(from) / 1000))
        _end = State(initialValue: String(Double(to) / 1000))
    }

    private var range: Range<Int64>? {
        guard let a = Double(start), let b = Double(end),
              let from = Int64(exactly: (a * 1000).rounded()), let to = Int64(exactly: (b * 1000).rounded()),
              from >= 0, from < to, let media = snapshot.media, to <= media.durationMilliseconds else { return nil }
        return from..<to
    }

    var body: some View {
        let current = range
        let old = selected.isEmpty ? current.map { range in
            snapshot.cues.filter { range.overlaps($0.startMilliseconds..<$0.endMilliseconds) }
        } ?? [] : selected
        let cutsCue = current.map { range in
            old.contains { $0.startMilliseconds < range.lowerBound || $0.endMilliseconds > range.upperBound }
        } ?? false
        ModalSheetScaffold(title: L("局部重新转写"), icon: "waveform", width: 580) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(L("开始（秒）"))
                    TextField("0", text: $start)
                    Text(L("结束（秒）"))
                    TextField("30", text: $end)
                }.textFieldStyle(.roundedBorder).disabled(operation != nil || !selected.isEmpty)
                if current == nil { Text(L("请输入媒体内的有效时间范围。")).foregroundStyle(.orange) }
                if cutsCue {
                    Button(L("扩展到完整字幕边界")) {
                        guard let current else { return }
                        start = String(Double(min(current.lowerBound, old.map(\.startMilliseconds).min() ?? current.lowerBound)) / 1000)
                        end = String(Double(max(current.upperBound, old.map(\.endMilliseconds).max() ?? current.upperBound)) / 1000)
                    }
                }
                Text(L("沿用任务的转写设置。确认替换后，范围内的旧字幕及译文会被新原文取代。")).font(.caption)
                if snapshot.checkpoint?.parameters.transcription.cloud != nil { Text(L("所选音频将发送至任务配置的云端转写服务。")).foregroundStyle(.orange) }
                if let error { Text(error).foregroundStyle(.red) }
                if operation != nil { ProgressView() }
                List {
                    Section(L("原字幕")) { ForEach(old) { line($0) } }
                    if !preview.isEmpty {
                        Section(L("新字幕")) { ForEach(preview) { line($0) } }
                    }
                }.frame(minHeight: 220, maxHeight: 420)
            }.padding()
        } footerLeading: {
            Button(L("取消")) { operation?.cancel(); dismiss() }
        } footerTrailing: {
            if preview.isEmpty {
                Button(L("预览转写")) {
                    guard let current else { return }
                    error = nil
                    operation = Task {
                        defer { operation = nil }
                        do {
                            preview = try await queue.previewTranscription(taskID: taskID, item: snapshot, range: current)
                        } catch is CancellationError { return }
                        catch { self.error = error.localizedDescription }
                    }
                }.disabled(operation != nil || current == nil || cutsCue)
            } else {
                Button(L("确认替换")) {
                    do {
                        var item = snapshot
                        try item.replaceSelection(old, with: preview)
                        try save(item, snapshot)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.disabled(current == nil || cutsCue)
            }
        }
        .onChange(of: current) { preview = []; error = nil }
        .onDisappear { operation?.cancel() }
    }

    private func line(_ cue: SubtitleCue) -> some View {
        VStack(alignment: .leading) {
            Text(TimecodeFormatter.formatTimestamp(milliseconds: cue.startMilliseconds)).font(.caption.monospacedDigit())
            Text(cue.sourceText)
            if case .succeeded(let text, _) = cue.translation { Text(text).foregroundStyle(.secondary) }
        }
    }
}
