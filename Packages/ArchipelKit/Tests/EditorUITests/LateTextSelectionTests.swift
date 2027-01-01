import AppKit
@testable import EditorUI
import SwiftUI
import Testing
import TestSupport

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct LateTextSelectionTests {
    private func host(_ delay: TextSelectionDelay?, _ text: String = MarkdownSamples.kitchenSink, isStreaming: Bool = false) -> NSHostingView<some View> {
        let view = NSHostingView(rootView: MarkdownText(text, isStreaming: isStreaming).frame(width: 600).environment(\.textSelectionDelay, delay))
        view.layoutSubtreeIfNeeded()
        return view
    }

    /// Counts all subviews. SwiftUI adds one for each selectable text, which the delay puts off.
    private func views(in view: NSView) -> Int {
        view.subviews.reduce(view.subviews.count) { $0 + views(in: $1) }
    }

    /// Nothing may move when a text becomes selectable.
    @Test func textsLookTheSameBeforeTheyCanBeSelected() async throws {
        let (late, early) = (host(TextSelectionDelay()), host(nil))
        #expect(late.fittingSize == early.fittingSize)
        #expect(views(in: late) < views(in: early))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 800), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = late
        try await waitUntil("the texts can be selected") {
            late.layoutSubtreeIfNeeded()
            return views(in: late) >= views(in: early)
        }
    }

    /// Rebuilding a block that is still streaming in would lose its colors.
    @Test func aBlockThatStreamsInIsSelectableFromTheStart() {
        let code = "```swift\nlet a = 1\n"
        #expect(views(in: host(TextSelectionDelay(), code)) < views(in: host(nil, code)))
        #expect(views(in: host(TextSelectionDelay(), code, isStreaming: true)) == views(in: host(nil, code, isStreaming: true)))
    }
}
