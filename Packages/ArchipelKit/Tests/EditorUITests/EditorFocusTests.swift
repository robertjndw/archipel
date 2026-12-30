import AppKit
import Testing
@testable import EditorUI

@MainActor
struct EditorFocusTests {
    private final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    private final class KeyView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    /// A file can take a while to load, and its editor only asks for the keyboard then.
    @Test func anEditorOnlyTakesTheKeyboardWhileItIsFree() {
        let window = KeyWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let url = URL(filePath: "/tmp/editor-focus-\(UUID().uuidString).swift")
        let view = CodeScrollView(buffer: TextBuffer.previewSample(url: url, text: "let a = 1\n"))
        defer { view.detach() }
        let list = KeyView()
        window.contentView?.addSubview(list)
        window.contentView?.addSubview(view)

        window.makeFirstResponder(list)
        EditorFocus.request(url)
        #expect(window.firstResponder === list)

        window.makeFirstResponder(nil)
        EditorFocus.request(url)
        #expect(window.firstResponder === view.textView)
    }
}
