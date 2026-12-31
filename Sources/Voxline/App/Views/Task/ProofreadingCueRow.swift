import SwiftUI
import VoxlineCore
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct ProofreadingCueRow: View {
    let cue: SubtitleCue
    @Bindable var session: ProofreadingSession
    let isActive: Bool
    #if os(macOS)
    private enum Field { case source, translation }
    @FocusState private var field: Field?
    #endif
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1
    @State private var isHovered = false
    var isPast = false
    let canRetranslate: Bool
    let isTaskRunning: Bool

    let onSeek: (Int64) -> Void
    let onRetranslate: (SubtitleCue) -> Void
    let onPolish: ((SubtitleCue) -> Void)?
    var onSaveEdit: (() -> Void)? = nil
    let onDelete: (SubtitleCue) -> Void

    private var appearance: AppearanceManager { AppearanceManager.shared }
    private var isEditing: Bool { onSaveEdit != nil && session.editingSnapshot?.id == cue.id }
    private var actionsDisabled: Bool { isTaskRunning || session.editingSnapshot?.id != nil }
    private var issues: [ProofreadingIssue] { session.qualityIssues[cue.id] ?? [] }

    var body: some View {
        let density = appearance.cueDensity
        let accent = appearance.accentColor
        HStack(alignment: .top, spacing: 10) {
            if session.isSelecting {
                let selected = session.selectedCueIDs.contains(cue.id)
                Button {
                    if selected { session.selectedCueIDs.remove(cue.id) } else { session.selectedCueIDs.insert(cue.id) }
                } label: {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3).foregroundStyle(selected ? accent : .secondary)
                }
                .buttonStyle(.plain).accessibilityLabel(selected ? L("取消选择") : L("选择")).padding(.top, 2)
            }
            #if os(macOS)
            timestamp.frame(width: 86, alignment: .leading).padding(.top, 3)
            textContent.frame(maxWidth: .infinity, alignment: .leading)
            actions
            #else
            VStack(alignment: .leading, spacing: density.blockSpacing) {
                HStack { timestamp; Spacer(); actions }
                textContent
            }
            #endif
        }
        #if os(macOS)
        .padding(.horizontal, 10).padding(.vertical, density.verticalPadding(readingMode: session.readingMode))
        #else
        .padding(.horizontal, 14).padding(.vertical, density.verticalPadding(readingMode: session.readingMode))
        #endif
        .modifier(CueHighlight(isActive: isActive, isPast: isPast, isHovered: isHovered, isEditing: isEditing))
        #if os(macOS)
        .onHover { isHovered = $0 }
        #endif
        .contextMenu { actionMenuItems }
    }

    private var timestamp: some View {
        Button { onSeek(cue.startMilliseconds) } label: {
            CueTimestamp(milliseconds: cue.startMilliseconds, isActive: isActive, readingMode: session.readingMode && !isEditing)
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
        let density = appearance.cueDensity
        return VStack(alignment: .leading, spacing: density.blockSpacing) {
            if isEditing {
                inlineField(L("原文内容"), text: $session.sourceDraft, font: .system(size: scale * appearance.effectiveSourceFontSize(readingMode: session.readingMode),
                                                       weight: .medium, design: appearance.subtitleFont.design), border: appearance.accentColor.opacity(0.5))
                    #if os(macOS)
                    .focused($field, equals: .source)
                    #endif
                inlineField(L("译文内容"), text: $session.translationDraft, font: .system(size: scale * appearance.effectiveTranslationFontSize(readingMode: session.readingMode),
                                                       design: appearance.subtitleFont.design), border: appearance.listTranslationColor.opacity(0.4))
                    #if os(macOS)
                    .focused($field, equals: .translation)
                    #endif
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    let speaker = session.speakerLabel(for: cue)
                    if speaker != nil || !issues.isEmpty {
                        HStack(spacing: 6) {
                            if let speaker {
                                Text(speaker.hasPrefix("Speaker ") ? L("说话人 \(String(speaker.dropFirst(8)))") : speaker)
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Color.secondary.opacity(0.14), in: .capsule)
                                    .foregroundStyle(.secondary)
                            }
                            if !issues.isEmpty {
                                let tooltip = issues.map(\.summary).joined(separator: "\n")
                                Menu {
                                    ForEach(issues, id: \.self) { issue in Text(issue.summary) }
                                    Button(L("本次忽略")) { session.ignoreIssues(for: cue) }
                                } label: {
                                    Label(L("待检查"), systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption).foregroundStyle(.orange)
                                }
                                #if os(macOS)
                                .menuStyle(.borderlessButton)
                                #endif
                                .fixedSize()
                                .accessibilityLabel(tooltip)
                                .help(tooltip)
                            }
                        }
                    }
                    CueLines(cue: cue, isActive: isActive, previewKind: session.previewKind,
                             readingMode: session.readingMode)
                }
                .contentShape(Rectangle())
                .onTapGesture { onSeek(cue.startMilliseconds) }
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
        Button(L("调整时间"), systemImage: "timer") { session.sheet = .timing(cue) }.disabled(actionsDisabled)
        Button(L("拆分字幕"), systemImage: "scissors") { session.sheet = .splitting(cue) }.disabled(actionsDisabled)
        if let nextCue = session.nextCue(after: cue) { Button(L("与下一句合并"), systemImage: "arrow.triangle.merge") { session.sheet = .merging([cue, nextCue]) }.disabled(actionsDisabled) }
        if canRetranslate {
            Divider()
            Button(L("重译"), systemImage: "arrow.triangle.2.circlepath") { onRetranslate(cue) }.disabled(actionsDisabled)
            if let onPolish, cue.hasTranslation {
                Button(L("润色"), systemImage: "sparkles") { onPolish(cue) }.disabled(actionsDisabled)
            }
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

}

struct CueTimestamp: View {
    let milliseconds: Int64
    let isActive: Bool
    var readingMode = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let appearance = AppearanceManager.shared
        let total = milliseconds / 1000
        let time = String(format: "%02lld:%02lld", total / 60, total % 60)
        let precise = time + String(format: ".%03lld", milliseconds % 1000)
        #if os(macOS)
        let inactiveColor: Color = !reduceTransparency && WorkspaceListSurface.hasWallpaper() ? Color.primary.opacity(0.68) : Color.secondary
        #else
        let inactiveColor: Color = Color.secondary
        #endif
        HStack(spacing: 4) {
            if isActive && appearance.activeCueHighlight == .textEmphasis {
                Image(systemName: "play.fill").font(.system(size: 8))
            }
            Text(readingMode ? time : precise)
                .accessibilityLabel(precise)
                .font(.system(size: 11, weight: isActive ? .semibold : .medium, design: .monospaced))
        }
        .foregroundStyle(isActive ? appearance.accentColor : inactiveColor)
    }
}

struct CueHighlight: ViewModifier {
    let isActive: Bool
    let isPast: Bool
    var isHovered = false
    var isEditing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let appearance = AppearanceManager.shared
        let highlight = appearance.activeCueHighlight
        let accent = appearance.accentColor
        content
            .background {
                if isActive && highlight == .backgroundAndBar {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(accent.opacity(0.12))
                } else if isHovered {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.secondary.opacity(0.06))
                }
            }
            .overlay {
                if isActive && highlight == .textEmphasis {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(accent.opacity(0.35), lineWidth: 1)
                }
            }
            .overlay(alignment: .leading) {
                if isActive && (highlight == .backgroundAndBar || highlight == .barOnly) {
                    Capsule().fill(accent).frame(width: highlight == .barOnly ? 4 : 3.5)
                        .padding(.vertical, 6).padding(.leading, 3)
                        .transition(reduceMotion ? .identity : .opacity)
                }
            }
            .opacity(appearance.dimPlayedCues && isPast && !isActive && !isHovered && !isEditing ? 0.8 : 1)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isActive)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: isHovered)
    }
}

struct CueLines: View {
    let cue: SubtitleCue
    let isActive: Bool
    var previewKind: SRTOutputKind = .bilingual
    var readingMode = false
    private var appearance: AppearanceManager { AppearanceManager.shared }
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    @ViewBuilder
    var body: some View {
        if appearance.bilingualOrder == .translationFirst && previewKind == .bilingual {
            translationLine
            sourceLine
        } else {
            if previewKind != .translation { sourceLine }
            if previewKind != .source { translationLine }
        }
    }

    private var sourceLine: some View {
        let emphasized = isActive && appearance.activeCueHighlight == .textEmphasis
        return Text(cue.sourceText)
            .font(.system(size: scale * appearance.effectiveSourceFontSize(readingMode: readingMode),
                          weight: isActive ? .semibold : .medium, design: appearance.subtitleFont.design))
            .foregroundStyle(emphasized ? appearance.accentColor : .primary)
            .lineSpacing(appearance.cueDensity.sourceLineSpacing)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var translationLine: some View {
        switch cue.translation {
        case .succeeded(let trans, _):
            let emphasized = isActive && appearance.activeCueHighlight == .textEmphasis && previewKind == .translation
            Text(trans)
                .font(.system(size: scale * appearance.effectiveTranslationFontSize(readingMode: readingMode),
                              weight: isActive ? .semibold : .regular, design: appearance.subtitleFont.design))
                .foregroundStyle(emphasized ? appearance.accentColor : (previewKind == .bilingual ? appearance.listTranslationColor : .primary))
                .lineSpacing(appearance.cueDensity.translationLineSpacing)
                .fixedSize(horizontal: false, vertical: true)
        case .failed(let reason):
            Text(L("翻译失败：\(reason)")).font(.caption).foregroundStyle(.red)
        case .pending:
            Text(L("待翻译")).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Shared player subtitle overlay used by macOS, iOS, and live appearance previews.
struct PlayerSubtitleOverlayView: View {
    let cues: [SubtitleCue]
    let previewKind: SRTOutputKind
    var backgroundOpacity: Double? = nil
    let horizontalInset: CGFloat
    let edgeInset: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var appearance: AppearanceManager { AppearanceManager.shared }

    var body: some View {
        let base = CGFloat(appearance.playerFontSize)
        let opacity = backgroundOpacity ?? appearance.playerBackgroundOpacity
        let order = appearance.effectivePlayerBilingualOrder
        let sourceSize: CGFloat = previewKind == .bilingual ? max(11, base - 3) : base + 1
        let translationSize: CGFloat = previewKind == .bilingual ? base : base + 1
        let gradient = appearance.playerStyle == .gradient && !reduceTransparency && opacity > 0
        let top = appearance.playerPosition == .top
        let needsTextShadow = !reduceTransparency && (gradient || opacity < 0.2)

        VStack(spacing: 8) {
            ForEach(cues) { cue in
                VStack(spacing: 3) {
                    if order == .translationFirst && previewKind == .bilingual {
                        translationText(for: cue, size: translationSize)
                        sourceText(for: cue, size: sourceSize)
                    } else {
                        if previewKind != .translation { sourceText(for: cue, size: sourceSize) }
                        if previewKind != .source { translationText(for: cue, size: translationSize) }
                    }
                }
            }
        }
        .multilineTextAlignment(.center)
        .shadow(color: needsTextShadow ? .black.opacity(0.85) : .clear, radius: needsTextShadow ? 3 : 0, y: needsTextShadow ? 1 : 0)
        .padding(.horizontal, 16).padding(.vertical, 9)
        .subtitleOverlaySurface(backgroundOpacity: gradient ? 0 : opacity)
        .padding(.horizontal, horizontalInset)
        .padding(top ? .top : .bottom, edgeInset)
        .frame(maxWidth: .infinity)
        .background {
            if gradient {
                LinearGradient(stops: [.init(color: .black.opacity(opacity), location: 0),
                                       .init(color: .black.opacity(opacity), location: 0.65),
                                       .init(color: .clear, location: 1)],
                               startPoint: top ? .top : .bottom, endPoint: top ? .bottom : .top)
            }
        }
        .allowsHitTesting(false)
    }

    private func sourceText(for cue: SubtitleCue, size: CGFloat) -> some View {
        Text(cue.sourceText)
            .font(.system(size: size, weight: previewKind == .bilingual ? .medium : .semibold, design: appearance.subtitleFont.design))
            .foregroundStyle(previewKind == .bilingual ? .white.opacity(0.85) : .white)
    }

    @ViewBuilder
    private func translationText(for cue: SubtitleCue, size: CGFloat) -> some View {
        if case .succeeded(let trans, _) = cue.translation, cue.hasTranslation {
            Text(trans)
                .font(.system(size: size, weight: previewKind == .bilingual ? .bold : .semibold, design: appearance.subtitleFont.design))
                .foregroundStyle(previewKind == .bilingual ? appearance.playerTranslationColor : .white)
        } else {
            let isFailed: Bool = if case .failed = cue.translation { true } else { false }
            Text(isFailed ? L("翻译失败") : L("未翻译")).font(.caption).foregroundStyle(.orange)
        }
    }
}
