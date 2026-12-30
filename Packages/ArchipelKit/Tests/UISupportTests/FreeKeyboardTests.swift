import AppKit
import Testing
@testable import UISupport

@MainActor
struct FreeKeyboardTests {
    private final class KeyView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    @Test func onlyAViewBesideTheAskingOneHoldsTheKeyboard() {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let content = KeyView(), list = KeyView(), column = KeyView(), view = NSView()
        window.contentView = content
        content.addSubview(list)
        content.addSubview(column)
        column.addSubview(view)

        window.makeFirstResponder(nil)
        #expect(window.isKeyboardFree() && window.isKeyboardFree(for: view))
        window.makeFirstResponder(content)
        #expect(window.isKeyboardFree() && window.isKeyboardFree(for: view))
        // The hosting view of a split view's column.
        window.makeFirstResponder(column)
        #expect(window.isKeyboardFree(for: view) && !window.isKeyboardFree())
        window.makeFirstResponder(list)
        #expect(!window.isKeyboardFree() && !window.isKeyboardFree(for: view))
    }
}
