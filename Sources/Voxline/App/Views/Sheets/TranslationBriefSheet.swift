import SwiftUI
import VoxlineCore

/// Edits per-media translation synopsis, style notes and terminology glossary.
struct TranslationBriefSheet: View {
    let initialBrief: TranslationBrief?
    let glossaryOnly: Bool
    let onCommit: (TranslationBrief?) throws -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var synopsis: String
    @State private var styleNotes: String
    @State private var entries: [EditableEntry]
    @State private var errorMessage: String?

    private struct EditableEntry: Identifiable {
        let id = UUID()
        var source: String
        var target: String
    }

    init(initialBrief: TranslationBrief?, glossaryOnly: Bool = false, onCommit: @escaping (TranslationBrief?) throws -> Void) {
        self.glossaryOnly = glossaryOnly
        self.initialBrief = initialBrief
        self.onCommit = onCommit
        _synopsis = State(initialValue: initialBrief?.synopsis ?? "")
        _styleNotes = State(initialValue: initialBrief?.styleNotes ?? "")
        _entries = State(initialValue: (initialBrief?.glossary ?? []).map { EditableEntry(source: $0.source, target: $0.target) })
    }

    var body: some View {
        ModalSheetScaffold(title: glossaryOnly ? L("常用术语") : L("术语与简报"), icon: "book.pages", width: 520, minHeight: 460, maxHeight: 680) {
            Form {
                if glossaryOnly {
                    Text(L("保存后用于当前任务和同一目标语言的新任务。其他已保存任务不受影响。"))
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Section(L("背景与风格")) {
                        LabeledContent(L("内容简报")) {
                            BorderedTextEditor(text: $synopsis, minHeight: 68, font: .callout)
                        }
                        TextField(L("语气与风格"), text: $styleNotes, prompt: Text(L("选填：例如口语化、技术严谨、保留英文缩写")))
                    }
                }
                Section {
                    if entries.isEmpty {
                        Text(L("暂无术语条目。添加专有名词或人名对照，译文与润色将统一遵循。"))
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach($entries) { $entry in
                            HStack(spacing: 8) {
                                TextField(L("原文术语"), text: $entry.source)
                                Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.tertiary)
                                TextField(L("目标译法"), text: $entry.target)
                                Button(role: .destructive) {
                                    entries.removeAll { $0.id == entry.id }
                                } label: { Image(systemName: "minus.circle.fill").foregroundStyle(.red) }
                                    .buttonStyle(.plain).accessibilityLabel(L("删除"))
                            }
                        }
                    }
                    Button {
                        entries.append(EditableEntry(source: "", target: ""))
                    } label: {
                        Label(L("添加术语"), systemImage: "plus")
                    }
                } header: {
                    Text(L("术语表"))
                }
                if let errorMessage {
                    Section { InlineBanner(errorMessage, tone: .error, icon: "exclamationmark.circle") }
                }
            }
            .formStyle(.grouped)
        } footerLeading: {
            if initialBrief != nil {
                Button(glossaryOnly ? L("清空术语") : L("清空简报"), role: .destructive) {
                    synopsis = ""
                    styleNotes = ""
                    entries.removeAll()
                }
            }
        } footerTrailing: {
            Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(L("保存"), action: save).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
    }

    private func save() {
        do {
            let nonEmptyEntries = entries.filter {
                !$0.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                !$0.target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let glossary = nonEmptyEntries.map { TranslationGlossaryEntry(source: $0.source, target: $0.target) }
            let brief = TranslationBrief(synopsis: synopsis, styleNotes: styleNotes, glossary: glossary)
            if brief.isEmpty {
                try onCommit(nil)
            } else {
                try brief.validate()
                try onCommit(brief)
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
