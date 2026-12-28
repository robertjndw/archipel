import AppKit
import Carbon
import Testing
@testable import TerminalKit

struct TerminalInputTests {
    private func input(_ key: Int, _ modifiers: NSEvent.ModifierFlags = [], isComposing: Bool = false) -> TerminalInput? {
        TerminalInput(keyCode: UInt16(key), modifiers: modifiers, isComposing: isComposing)
    }

    @Test func typingAndHistoryLeaveText() {
        #expect(input(kVK_ANSI_A) == .text)
        #expect(input(kVK_ANSI_A, .shift) == .text)
        #expect(input(kVK_UpArrow, [.function, .numericPad]) == .text)
    }

    @Test func onlyAPlainReturnSubmits() {
        #expect(input(kVK_Return) == .submitted)
        #expect(input(kVK_ANSI_KeypadEnter, .numericPad) == .submitted)
        #expect(input(kVK_Return, .shift) == .text)
        #expect(input(kVK_Return, .option) == .text)
        #expect(input(kVK_Return, isComposing: true) == .text)
        #expect(input(kVK_Return, .command) == nil)
    }

    @Test func otherKeysAddNothing() {
        #expect(input(kVK_ANSI_K, .command) == nil)
        #expect(input(kVK_ANSI_C, .control) == nil)
        #expect(input(kVK_Escape) == nil)
        #expect(input(kVK_Tab, .shift) == nil)
        #expect(input(kVK_Delete) == nil)
        #expect(input(kVK_LeftArrow) == nil)
    }
}
