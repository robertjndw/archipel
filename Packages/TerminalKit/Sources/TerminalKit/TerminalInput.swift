import AppKit
import Carbon

/// What the user did to the line a program is reading, as far as the keyboard tells. Only what comes
/// from the user counts, not `sendText` and `sendKey`.
public enum TerminalInput: Equatable, Sendable {
    /// Something was typed, pasted or taken from the history.
    case text
    /// Return was pressed.
    case submitted

    /// Nil for a key that adds nothing: shortcuts, moving the cursor and deleting.
    init?(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, isComposing: Bool = false) {
        guard modifiers.isDisjoint(with: [.command, .control]) else { return nil }
        switch Int(keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter:
            // With Shift or Option it starts a new line, and an input method takes it to accept a word.
            self = isComposing || !modifiers.isDisjoint(with: [.shift, .option]) ? .text : .submitted
        case kVK_Tab, kVK_Escape, kVK_Delete, kVK_ForwardDelete, kVK_LeftArrow, kVK_RightArrow, kVK_DownArrow,
             kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown:
            return nil
        default:
            self = .text
        }
    }
}
