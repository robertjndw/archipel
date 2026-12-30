import ACPKit
import AppKit
@testable import ChatUI
import SwiftUI
import Testing
import TestSupport

/// Chats that follow one another in a pane, the way tabs do.
@MainActor
@Suite struct TranscriptReadingTests {
    private struct Pane: View {
        let session: ChatSession
        var body: some View {
            ChatView(session: session).id(ObjectIdentifier(session)).frame(width: 600, height: 500)
        }
    }

    private let window: NSWindow
    private let hosting: NSHostingView<Pane>
    private let first = Self.chat(turns: 40)
    private let second = Self.chat(turns: 60)

    init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        hosting = NSHostingView(rootView: Pane(session: first))
        window.contentView = hosting
    }

    private static func chat(turns: Int) -> ChatSession {
        var transcript = ChatTranscript()
        for turn in 0..<turns {
            transcript.appendUserPrompt([.text("Question \(turn)")])
            transcript.apply(.agentThoughtChunk(ContentChunk(content: .text("Thinking about \(turn).\n\nAnd again."), messageId: "thought-\(turn)")))
            // Of different heights, so a guess at the rows above is a wrong one.
            let lines = (0...(turn % 7) * 3).map { "Line \($0) of answer \(turn)." }.joined(separator: "\n\n")
            transcript.apply(.agentMessageChunk(ContentChunk(content: .text(lines), messageId: "answer-\(turn)")))
            transcript.endTurn(.endTurn)
        }
        return ChatSession(previewAgentName: "Claude Code", phase: .ready, transcript: transcript)
    }

    private var scrollView: NSScrollView? {
        func find(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > 1000 { return scroll }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(in: hosting)
    }

    private var distanceFromEnd: CGFloat {
        guard let scrollView, let document = scrollView.documentView else { return .infinity }
        return document.frame.height - scrollView.documentVisibleRect.maxY
    }

    /// The words on screen, the only thing that says the reader is back at the same line: the scroll
    /// offset is another one after the rows above were guessed anew.
    private func picture() throws -> NSBitmapImageRep {
        let visible = NSRect(x: 0, y: 100, width: 560, height: 200)
        let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: visible))
        hosting.cacheDisplay(in: visible, to: bitmap)
        return bitmap
    }

    /// Up to one pixel up or down: on a Retina display the place is rounded to half a point.
    private func showSameLines(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) throws -> Bool {
        guard a.pixelsHigh == b.pixelsHigh, a.bytesPerRow == b.bytesPerRow else { return false }
        let (row, height) = (a.bytesPerRow, a.pixelsHigh)
        let (x, y) = (try #require(a.bitmapData), try #require(b.bitmapData))
        return (-1...1).contains { shift in
            memcmp(x + row * max(0, shift), y + row * max(0, -shift), row * (height - abs(shift))) == 0
        }
    }

    private func settle() async throws {
        for _ in 0..<15 {
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func show(_ session: ChatSession) async throws {
        hosting.rootView = Pane(session: session)
        try await settle()
    }

    /// The view gets there in steps of its own, which can take longer than `settle()` on a busy Mac.
    private func waitUntilAtEnd() async throws {
        try await waitUntil("it is at its end") {
            hosting.layoutSubtreeIfNeeded()
            return distanceFromEnd < 2
        }
    }

    private func scrollUp(by distance: CGFloat) async throws {
        let scrollView = try #require(scrollView)
        // In steps, as a hand would: the rows on the way are built and measured.
        for _ in 0..<10 {
            let visible = scrollView.documentVisibleRect
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: visible.minY - distance / 10))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        try await settle()
    }

    @Test func anotherChatOpensAtItsEnd() async throws {
        try await settle()
        try await scrollUp(by: 2000)
        #expect(distanceFromEnd > 1000)
        try await show(second)
        try await waitUntilAtEnd()
        #expect(second.viewState.reading.isFollowing)
    }

    @Test func aChatComesBackWhereItWasLeft() async throws {
        try await settle()
        try await scrollUp(by: 2345)
        let left = try picture()
        try await show(second)
        let other = try picture()
        #expect(try !showSameLines(other, left))
        try await show(first)
        #expect(!first.viewState.reading.isFollowing)
        try await waitUntil("it shows the same lines") {
            hosting.layoutSubtreeIfNeeded()
            return (try? showSameLines(picture(), left)) == true
        }
    }

    @Test func aChatLeftAtItsEndFollowsWhatCameSince() async throws {
        try await settle()
        try await show(second)
        first.transcript.appendUserPrompt([.text("One more")])
        first.transcript.apply(.agentMessageChunk(ContentChunk(content: .text(String(repeating: "New text.\n\n", count: 40)), messageId: "late")))
        try await show(first)
        try await waitUntilAtEnd()
    }

    @Test func openRowsStayWithTheirChat() async throws {
        first.viewState.reading.expanded = ["thought-39"]
        try await settle()
        try await show(second)
        #expect(second.viewState.reading.expanded.isEmpty)
        #expect(first.viewState.reading.expanded == ["thought-39"])
    }

    @Test func theAnchorIsTheFirstRowOnScreen() {
        let tops: [String: CGFloat] = ["a": 0, "b": 100, "c": 400]
        let heights: [String: CGFloat] = ["a": 100, "b": 300, "c": 50]
        #expect(TranscriptReading.anchor(offset: 0, tops: tops, heights: heights) == .init(rowID: "a", depth: 0))
        #expect(TranscriptReading.anchor(offset: 250, tops: tops, heights: heights) == .init(rowID: "b", depth: 150))
        #expect(TranscriptReading.anchor(offset: 400, tops: tops, heights: heights) == .init(rowID: "c", depth: 0))
        #expect(TranscriptReading.anchor(offset: 500, tops: tops, heights: heights) == nil)
    }
}
