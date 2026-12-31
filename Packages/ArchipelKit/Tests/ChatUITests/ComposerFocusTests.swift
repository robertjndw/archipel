import AppKit
@testable import ChatUI
import SwiftUI
import Testing
import TestSupport

/// Which mounting composer takes the cursor, in a whole chat beside a view that may have it.
@MainActor
@Suite struct ComposerFocusTests {
    private final class KeyView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    private struct Host: View {
        let session: ChatSession
        let focusOnMount: Bool
        var tookDrop: @MainActor () -> Void = {}
        var body: some View {
            ChatView(session: session, actions: ChatViewActions(tookDrop: tookDrop), focusOnMount: focusOnMount).frame(width: 600, height: 500)
        }
    }

    /// A file dragged in from another app, as AppKit passes it to the view it is dropped on.
    @MainActor private final class Drag: NSObject, @MainActor NSDraggingInfo {
        let draggingPasteboard = NSPasteboard.withUniqueName()
        var draggingFormation = NSDraggingFormation.default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1

        init(file: URL) {
            draggingPasteboard.clearContents()
            draggingPasteboard.writeObjects([file as NSURL])
        }

        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { .copy }
        var draggingLocation: NSPoint { .zero }
        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }

        func slideDraggedImage(to screenPoint: NSPoint) {}
        func resetSpringLoading() {}
        func enumerateDraggingItems(
            options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {}
    }

    private let window: NSWindow
    private let hosting: NSHostingView<Host>
    /// The terminal in the next pane.
    private let neighbor = KeyView(frame: NSRect(x: 600, y: 0, width: 100, height: 500))
    private let session: ChatSession

    init() {
        session = ChatSession(previewAgentName: "Claude Code", phase: .starting(.preparing))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        hosting = NSHostingView(rootView: Host(session: session, focusOnMount: true))
        hosting.frame = NSRect(x: 0, y: 0, width: 600, height: 500)
        window.contentView?.addSubview(hosting)
        window.contentView?.addSubview(neighbor)
        hosting.layoutSubtreeIfNeeded()
    }

    private var composer: ComposerNSTextView? {
        func find(in view: NSView) -> ComposerNSTextView? {
            view as? ComposerNSTextView ?? view.subviews.lazy.compactMap(find).first
        }
        return find(in: hosting)
    }

    private var composerHasKeyboard: Bool { composer != nil && window.firstResponder === composer }

    private func finishStarting() async throws {
        session.phase = .ready
        try await waitUntil("the composer is there") {
            hosting.layoutSubtreeIfNeeded()
            return composer?.window != nil
        }
        // A claim is carried out on the next turn of the run loop.
        for _ in 0..<5 { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// The text view gets the drop, so the chat around it never sees it.
    @Test func filesDroppedOnTheTextBringTheKeyboard() async throws {
        var drops = 0
        hosting.rootView = Host(session: session, focusOnMount: false, tookDrop: { drops += 1 })
        try await finishStarting()
        window.makeFirstResponder(neighbor)
        let drag = Drag(file: URL(filePath: "/etc/hosts"))
        defer { drag.draggingPasteboard.releaseGlobally() }
        #expect(composer?.performDragOperation(drag) == true)
        #expect(composerHasKeyboard)
        #expect(drops == 1)
    }

    @Test func aChatThatFinishesStartingTakesAFreeKeyboard() async throws {
        window.makeFirstResponder(nil)
        try await finishStarting()
        #expect(composerHasKeyboard)
    }

    @Test func aChatThatFinishesStartingLeavesTheKeyboardWhereTheUserWent() async throws {
        window.makeFirstResponder(neighbor)
        try await finishStarting()
        #expect(window.firstResponder === neighbor)
    }

    /// Asked for while there was no composer, which is no reason to take the keyboard later.
    @Test func anOldRequestDoesNotTakeTheKeyboardEither() async throws {
        session.requestComposerFocus()
        window.makeFirstResponder(neighbor)
        try await finishStarting()
        #expect(window.firstResponder === neighbor)
    }

    @Test func aChatInAnotherPaneOnlyTakesTheKeyboardOnceItsPaneIsFocused() async throws {
        hosting.rootView = Host(session: session, focusOnMount: false)
        window.makeFirstResponder(nil)
        try await finishStarting()
        #expect(!composerHasKeyboard)

        hosting.rootView = Host(session: session, focusOnMount: true)
        try await waitUntil("the composer has the keyboard") {
            hosting.layoutSubtreeIfNeeded()
            return composerHasKeyboard
        }
    }

    @Test func aRequestTakesTheKeyboardFromAnyone() async throws {
        window.makeFirstResponder(neighbor)
        try await finishStarting()
        session.requestComposerFocus()
        try await waitUntil("the composer has the keyboard") {
            hosting.layoutSubtreeIfNeeded()
            return composerHasKeyboard
        }
    }
}
