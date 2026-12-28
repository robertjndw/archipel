import AppKit
import SwiftUI
import Testing
@testable import TerminalKit

extension TerminalAppTests {
    /// Whether a terminal that comes on screen takes the keyboard.
    @MainActor @Suite(.timeLimit(.minutes(1)))
    struct TerminalFocusTests {
        private final class KeyView: NSView {
            override var acceptsFirstResponder: Bool { true }
        }

        private let app: TerminalApp
        private let window: NSWindow
        /// The sidebar's list, or anything else beside the terminal.
        private let list = KeyView(frame: NSRect(x: 0, y: 0, width: 100, height: 400))

        init() throws {
            TerminalAppTests.useConfig
            app = try TerminalApp()
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView?.addSubview(list)
        }

        private func show(_ session: TerminalSession) async throws {
            let hosting = NSHostingView(rootView: TerminalView(session: session, focusOnMount: true))
            hosting.frame = NSRect(x: 100, y: 0, width: 500, height: 400)
            window.contentView?.addSubview(hosting)
            hosting.layoutSubtreeIfNeeded()
            // The terminal looks whether it may take the keyboard a turn after it mounted.
            for _ in 0..<5 { try await Task.sleep(for: .milliseconds(20)) }
            #expect(session.view.window === window)
        }

        private func start() throws -> TerminalSession {
            try app.makeSession(.init(workingDirectory: FileManager.default.temporaryDirectory, command: "cat"))
        }

        @Test func itTakesAFreeKeyboard() async throws {
            let session = try start()
            defer { session.close() }
            window.makeFirstResponder(nil)
            try await show(session)
            #expect(window.firstResponder === session.view)
        }

        @Test func itLeavesTheKeyboardInAList() async throws {
            let session = try start()
            defer { session.close() }
            window.makeFirstResponder(list)
            try await show(session)
            #expect(window.firstResponder === list)
        }

        @Test func searchOpensWithoutTheKeyboard() async throws {
            let session = try start()
            defer { session.close() }
            window.makeFirstResponder(list)
            try await show(session)
            session.startSearch()
            let end = ContinuousClock.now + .seconds(10)
            while !session.search.isActive, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
            #expect(session.search.isActive)
        }
    }
}
