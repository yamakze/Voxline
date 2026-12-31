import SwiftUI
import VoxlineCore

struct SubtitleReplacementSheet: View {
    struct Input: Equatable {
        var query: String
        var replacement = ""
        var kind = SRTOutputKind.bilingual
        var sensitive = false
    }

    @State var snapshot: TaskMediaItem
    @State var selection: Set<UUID>
    @State var input: Input
    let save: (TaskMediaItem, TaskMediaItem) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var displayed: Input?
    @State private var matches: [SubtitleReplacement] = []
    @State private var error: String?

    var body: some View {
        ModalSheetScaffold(title: L("查找与替换"), icon: "magnifyingglass", width: 560) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    TextField(L("查找"), text: $input.query)
                    TextField(L("替换为"), text: $input.replacement)
                }.textFieldStyle(.roundedBorder)
                SubtitleKindPicker(title: L("字幕类型"), selection: $input.kind).pickerStyle(.segmented)
                Toggle(L("区分大小写"), isOn: $input.sensitive)
                if !selection.isEmpty { Text(L("已选 \(selection.count) 句")) }
                if let error { Text(error).foregroundStyle(.red) }
                Text(L("\(matches.reduce(0) { $0 + $1.count }) 处 · \(matches.count) 句"))
                List(matches, id: \.original.id) { match in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(match.original.sourceText).foregroundStyle(.secondary)
                            Text(match.updated.sourceText)
                            if case .succeeded(let old, _) = match.original.translation, match.original.translation != match.updated.translation {
                                Text(old).foregroundStyle(.secondary)
                                if case .succeeded(let text, _) = match.updated.translation { Text(text) }
                            }
                        }
                        Spacer()
                        Button(L("替换")) { apply([match]) }.buttonStyle(.bordered)
                    }
                }.frame(minHeight: 180, maxHeight: 360).disabled(displayed != input)
            }.padding()
        } footerLeading: {
            Button(L("关闭")) { dismiss() }
        } footerTrailing: {
            Button(L("全部替换")) { apply(matches) }.disabled(matches.isEmpty || displayed != input)
        }
        .task(id: input) { [input] in
            error = nil
            matches = []
            guard !input.query.isEmpty else { return }
            do {
                try await Task.sleep(for: .milliseconds(180))
                let results = try await SubtitleReplacement.matches(in: snapshot.cues, selection: selection, query: input.query,
                    replacement: input.replacement, kind: input.kind, caseSensitive: input.sensitive)
                try Task.checkCancellation()
                matches = results
                displayed = input
            } catch is CancellationError { return }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func apply(_ changes: [SubtitleReplacement]) {
        do {
            let updates = Dictionary(uniqueKeysWithValues: changes.map { ($0.original.id, $0.updated) })
            var item = snapshot
            try item.replaceSubtitles(item.cues.map { updates[$0.id] ?? $0 }, comparedTo: snapshot.cues)
            try save(item, snapshot)
            snapshot = item
            matches.removeAll { updates[$0.original.id] != nil }
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
