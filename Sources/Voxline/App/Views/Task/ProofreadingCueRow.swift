import SwiftUI
import VoxlineCore
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct ProofreadingCueRow: View {
    let cue: SubtitleCue
    let nextCue: SubtitleCue?
    @Bindable var session: ProofreadingSession
    let isActive: Bool
    #if os(macOS)
    private enum Field { case source, translation }
    @FocusState private var field: Field?
    #endif
    @State private var isHovered = false
    var isPast = false
    let canRetranslate: Bool
    let isTaskRunning: Bool

    let onSeek: (Int64) -> Void
    let onRetranslate: (SubtitleCue) -> Void
    var onSaveEdit: (() -> Void)? = nil
    let onAdjustTiming: (SubtitleCue) -> Void
    let onSplit: (SubtitleCue) -> Void
    let onMerge: ([SubtitleCue]) -> Void
    let onDelete: (SubtitleCue) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var isEditing: Bool { onSaveEdit != nil && session.editingSnapshot?.id == cue.id }
    private var actionsDisabled: Bool { isTaskRunning || session.editingSnapshot?.id != nil }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if session.isSelecting {
                let selected = session.selectedCueIDs.contains(cue.id)
                Button {
                    if selected { session.selectedCueIDs.remove(cue.id) } else { session.selectedCueIDs.insert(cue.id) }
                } label: {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3).foregroundStyle(selected ? Color.voxlineAccent : .secondary)
                }
                .buttonStyle(.plain).accessibilityLabel(selected ? L("取消选择") : L("选择")).padding(.top, 2)
            }
            #if os(macOS)
            timestamp.frame(width: 86, alignment: .leading).padding(.top, 3)
            textContent.frame(maxWidth: .infinity, alignment: .leading)
            actions
            #else
            VStack(alignment: .leading, spacing: 6) {
                HStack { timestamp; Spacer(); actions }
                textContent
            }
            #endif
        }
        #if os(macOS)
        .padding(.horizontal, 10).padding(.vertical, session.readingMode ? 10 : 5)
        #else
        .padding(.horizontal, 14).padding(.vertical, 10)
        #endif
        .background {
            if isActive { RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.voxlineActiveCueBackground) }
            else if isHovered { RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.secondary.opacity(0.06)) }
        }
        .overlay(alignment: .leading) {
            if isActive {
                Capsule().fill(Color.voxlineAccent).frame(width: 3.5).padding(.vertical, 6).padding(.leading, 3)
                    .transition(reduceMotion ? .identity : .opacity)
            }
        }
        .opacity(isPast && !isActive && !isHovered && !isEditing ? 0.8 : 1)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isActive)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: isHovered)
        #if os(macOS)
        .onHover { isHovered = $0 }
        #endif
        .contextMenu { actionMenuItems }
    }

    private var timestamp: some View {
        Button { onSeek(cue.startMilliseconds) } label: {
            Text(formatCueTimestamp(cue.startMilliseconds))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var actions: some View {
        if isEditing {
            Button(L("取消")) { session.cancelEditing() }.keyboardShortcut(.cancelAction).buttonStyle(.plain).font(.caption)
            if let onSaveEdit {
                Button(action: onSaveEdit) { Image(systemName: "checkmark.circle.fill").font(.caption) }
                    .buttonStyle(.plain).foregroundStyle(.tint).accessibilityLabel(L("保存")).help(L("保存"))
            }
        } else if !session.isSelecting {
            Menu { actionMenuItems } label: {
                Image(systemName: "ellipsis").font(.caption).frame(width: 20, height: 20).contentShape(Rectangle())
            }
            #if os(macOS)
            .menuStyle(.borderlessButton).fixedSize()
            .opacity(isActive || isHovered ? 1 : 0)
            #endif
            .menuIndicator(.hidden).buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel(L("更多操作"))
        }
    }

    private var textContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isEditing {
                inlineField(L("原文内容"), text: $session.sourceDraft, font: .system(size: 15, weight: .medium), border: Color.voxlineAccent.opacity(0.5))
                    #if os(macOS)
                    .focused($field, equals: .source)
                    #endif
                inlineField(L("译文内容"), text: $session.translationDraft, font: .system(size: 14), border: Color.voxlineTranslationText.opacity(0.4))
                    #if os(macOS)
                    .focused($field, equals: .translation)
                    #endif
            } else {
                if session.previewKind != .translation {
                    Text(cue.sourceText).font(.system(size: session.readingMode ? 19 : 16, weight: isActive ? .semibold : .medium)).lineSpacing(3)
                        .contentShape(Rectangle()).onTapGesture { onSeek(cue.startMilliseconds) }
                }
                if session.previewKind != .source {
                    switch cue.translation {
                    case .succeeded(let trans, _):
                        Text(trans).font(.system(size: session.readingMode ? 17 : 14, weight: isActive ? .semibold : .regular))
                            .foregroundStyle(session.previewKind == .bilingual ? Color.voxlineTranslationText : .primary)
                            .lineSpacing(2).contentShape(Rectangle()).onTapGesture { onSeek(cue.startMilliseconds) }
                    case .failed(let reason): Text(L("翻译失败：\(reason)")).font(.caption).foregroundStyle(.red)
                    case .pending: Text(L("待翻译")).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        #if os(macOS)
        .onChange(of: isEditing, initial: true) { _, editing in if editing { field = .source } }
        .onKeyPress(keys: [.tab]) { press in
            guard isEditing, press.modifiers.subtracting(.shift).isEmpty else { return .ignored }
            field = field == .source ? .translation : .source
            return .handled
        }
        #endif
    }

    private func inlineField(_ title: String, text: Binding<String>, font: Font, border: Color) -> some View {
        TextField(title, text: text).textFieldStyle(.plain).font(font)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.voxlineTextBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(border, lineWidth: 1))
    }

    @ViewBuilder
    private var actionMenuItems: some View {
        Button(L("编辑"), systemImage: "pencil") { session.beginEditing(cue) }.disabled(session.editingSnapshot?.id != nil)
        Button(L("调整时间…"), systemImage: "timer") { onAdjustTiming(cue) }.disabled(actionsDisabled)
        Button(L("拆分字幕…"), systemImage: "scissors") { onSplit(cue) }.disabled(actionsDisabled)
        if let nextCue { Button(L("与下一句合并…"), systemImage: "arrow.triangle.merge") { onMerge([cue, nextCue]) }.disabled(actionsDisabled) }
        if canRetranslate {
            Divider()
            Button(L("重新翻译"), systemImage: "arrow.triangle.2.circlepath") { onRetranslate(cue) }.disabled(actionsDisabled)
        }
        Divider()
        Button(L("复制原文"), systemImage: "doc.on.doc") { copyText(cue.sourceText) }
        Divider()
        Button(L("删除"), systemImage: "trash", role: .destructive) { onDelete(cue) }.disabled(actionsDisabled)
    }

    private func copyText(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = text
        #endif
    }

    private func formatCueTimestamp(_ milliseconds: Int64) -> String {
        let total = milliseconds / 1000
        return String(format: "%02lld:%02lld.%03lld", total / 60, total % 60, milliseconds % 1000)
    }
}
