#if os(macOS)
import SwiftUI

struct CueCommands: FocusedValueKey {
    typealias Value = CueCommands
    let play: (() -> Void)?
    let move: (Bool) -> Void
    let edit: (() -> Void)?
    let replay: (() -> Void)?
    let loop: (() -> Void)?
}

private struct AdvanceEditKey: FocusedValueKey {
    typealias Value = () -> Void
}

private struct FindSubtitleKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var cueCommands: CueCommands? {
        get { self[CueCommands.self] }
        set { self[CueCommands.self] = newValue }
    }
    var advanceEdit: (() -> Void)? {
        get { self[AdvanceEditKey.self] }
        set { self[AdvanceEditKey.self] = newValue }
    }
    var findSubtitle: (() -> Void)? {
        get { self[FindSubtitleKey.self] }
        set { self[FindSubtitleKey.self] = newValue }
    }
}

struct MacProofreadingCommands: Commands {
    @FocusedValue(\.findSubtitle) private var findSubtitle

    @FocusedValue(\.cueCommands) private var cues
    @FocusedValue(\.advanceEdit) private var advance

    var body: some Commands {
        CommandGroup(after: .textEditing) {
            Button(String(localized: "查找字幕…", bundle: appLocalizationBundle)) {
                findSubtitle?()
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(findSubtitle == nil)
        }
        CommandMenu(L("校对")) {
            Button(L("播放 / 暂停")) { cues?.play?() }.keyboardShortcut(.space, modifiers: []).disabled(cues?.play == nil)
            Button(L("上一句")) { cues?.move(false) }.keyboardShortcut(.upArrow, modifiers: []).disabled(cues == nil)
            Button(L("下一句")) { cues?.move(true) }.keyboardShortcut(.downArrow, modifiers: []).disabled(cues == nil)
            Button(L("重播当前句")) { cues?.replay?() }.keyboardShortcut("r", modifiers: []).disabled(cues?.replay == nil)
            Button(L("切换单句循环")) { cues?.loop?() }.keyboardShortcut("l", modifiers: []).disabled(cues?.loop == nil)
            Divider()
            Button(L("编辑当前句")) { cues?.edit?() }.keyboardShortcut(.return, modifiers: []).disabled(cues?.edit == nil)
            Button(L("保存并进入下一句")) { advance?() }.keyboardShortcut(.return).disabled(advance == nil)
        }
    }
}
#endif
