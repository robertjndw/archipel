import ACPKit
import AppKit
@testable import ChatUI
import SwiftUI
import Testing
import TestSupport

/// The cards above the composer in a whole chat, hosted in an offscreen window.
@MainActor
@Suite struct DockCardTests {
    private func host(_ session: ChatSession, height: CGFloat) throws -> (NSWindow, ComposerNSTextView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: height), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: ChatView(session: session).frame(width: 600, height: height))
        view.frame = NSRect(x: 0, y: 0, width: 600, height: height)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let composer = try #require(Self.descendants(of: view).compactMap { $0 as? ComposerNSTextView }.first)
        return (window, composer)
    }

    private static func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func patch(files: Int, id: Int = 1) -> ChatPermissionRequest {
        let lines = (1...20).map { "line \($0)" }.joined(separator: "\n")
        let call = ToolCall(
            toolCallId: "patch-\(id)", title: "Edit files", kind: .edit, status: .pending,
            content: (0..<files).map { .diff(path: "/tmp/\($0).swift", oldText: nil, newText: lines) }
        )
        return ChatPermissionRequest(
            id: .int(id), options: ChatPreviewSamples.permissionOptions, toolCall: call,
            requestedToolCall: ToolCallUpdate(toolCallId: call.toolCallId)
        )
    }

    private func session(asking requests: [ChatPermissionRequest] = [], elicitations: [ChatElicitation] = []) -> ChatSession {
        ChatSession(
            previewAgentName: "Codex", phase: .ready, transcript: ChatPreviewSamples.pendingEditConversation,
            permissionRequests: requests, elicitations: elicitations, isTurnRunning: true
        )
    }

    /// How far the composer's text is above the bottom of the pane. The card is on top of it, so
    /// one too tall for the pane pushes it down and out.
    private func composerBottom(_ session: ChatSession, height: CGFloat) async throws -> CGFloat {
        let (window, composer) = try host(session, height: height)
        // The diffs come off the main actor, and the card grows with them.
        let diffs = session.permissionRequests.flatMap(\.toolCall.diffs).map { DiffCache.Key(oldText: $0.oldText, newText: $0.newText) }
        try await waitUntil("the diffs are ready") { diffs.allSatisfy { session.diffCache.entry(for: $0).analysis != nil } }
        // The views hear of it, and the composer of its height, on later turns of the run loop.
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(20))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        window.contentView?.layoutSubtreeIfNeeded()
        return composer.convert(composer.bounds, to: nil).minY
    }

    @Test(arguments: [320, 700] as [CGFloat])
    func aLongCardLeavesTheComposerWhereItWas(height: CGFloat) async throws {
        let place = try await composerBottom(session(), height: height)
        #expect(place > 0)
        #expect(abs(try await composerBottom(session(asking: [patch(files: 6)]), height: height) - place) < 1)
        #expect(abs(try await composerBottom(session(elicitations: [ChatPreviewSamples.formQuestion]), height: height) - place) < 1)
        #expect(abs(try await composerBottom(session(elicitations: [ChatPreviewSamples.severalQuestions]), height: height) - place) < 1)
    }

    private func isCardScrolled(in window: NSWindow, composer: ComposerNSTextView) -> Bool {
        guard let content = window.contentView else { return false }
        content.layoutSubtreeIfNeeded()
        return Self.descendants(of: content).contains { view in
            guard let scroller = view as? NSScrollView, let document = scroller.documentView, document !== composer else { return false }
            // Not the transcript, which stands at its end.
            return scroller.convert(scroller.bounds, to: nil).minY < 200 && scroller.contentView.bounds.minY > 10
                && document.frame.height > scroller.frame.height
        }
    }

    @Test func submittingWithNothingChosenScrollsToTheProblem() async throws {
        let question = ChatElicitation(
            id: .int(1), message: "Which platforms?",
            content: .form(ElicitationSchema(fields: [
                ElicitationField(name: "platforms", title: "Platforms", isRequired: true, kind: .multipleChoice(.init(
                    options: (1...8).map { ElicitationOption(value: "\($0)", title: "Platform \($0)") }, minItems: 1
                ))),
            ])),
            sessionId: "preview"
        )
        let session = session(elicitations: [question])
        let (window, composer) = try host(session, height: 320)
        try await waitUntil("the card is laid out") { composer.convert(composer.bounds, to: nil).minY > 0 }
        #expect(!isCardScrolled(in: window, composer: composer))
        QuestionController(session: session, elicitation: question, actions: ChatViewActions(restart: {}, close: {})).submit()
        try await waitUntil("the problem is in sight") { isCardScrolled(in: window, composer: composer) }
    }

    @Test func theRowTheKeyboardIsOnScrollsIntoSight() async throws {
        let (window, composer) = try host(session(elicitations: [ChatPreviewSamples.severalQuestions]), height: 320)
        func scrolled() -> Bool { isCardScrolled(in: window, composer: composer) }
        try await waitUntil("the card is laid out") { composer.convert(composer.bounds, to: nil).minY > 0 }
        #expect(!scrolled())
        // Up from the first row goes to the last.
        composer.doCommand(by: #selector(NSResponder.moveUp(_:)))
        try await waitUntil("the last row is in sight") { scrolled() }
        composer.doCommand(by: #selector(NSResponder.moveDown(_:)))
        try await waitUntil("the question is back in sight") { !scrolled() }
    }

    private func pressReturn(isRepeat: Bool = false, in composer: ComposerNSTextView, window: NSWindow) throws {
        composer.keyDown(with: try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: isRepeat, keyCode: 36
        )))
    }

    @Test func aHeldReturnAnswersOneOfTheQueuedRequests() async throws {
        let session = session(asking: (1...4).map { patch(files: 1, id: $0) })
        let (window, composer) = try host(session, height: 700)
        window.makeFirstResponder(composer)
        try await Task.sleep(for: AskSettling.delay * 2)
        try await waitUntil("the first request is answered") {
            // A Return that comes before the card counts as read is swallowed.
            if session.permissionRequests.count == 4 { try? pressReturn(in: composer, window: window) }
            return session.permissionRequests.count < 4
        }
        // Long enough for the next card to count as read.
        let held = ContinuousClock.now + AskSettling.delay * 2
        while ContinuousClock.now < held {
            try pressReturn(isRepeat: true, in: composer, window: window)
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(session.permissionRequests.map(\.id) == [.int(2), .int(3), .int(4)])
    }

    @Test func aRequestIsSettledOnceItWasUpForAMoment() {
        let session = session()
        let start = ContinuousClock.now
        let first = AskSettling.Ask(session: ObjectIdentifier(session), request: .int(1))
        let second = AskSettling.Ask(session: ObjectIdentifier(session), request: .int(2))
        var settling = AskSettling()
        settling.show(first, at: start)
        #expect(!settling.isSettled(first, at: start + .milliseconds(100)))
        #expect(settling.isSettled(first, at: start + AskSettling.delay))
        // The next one starts over, also before it was shown.
        #expect(!settling.isSettled(second, at: start + .seconds(5)))
        settling.show(second, at: start + .seconds(5))
        #expect(!settling.isSettled(second, at: start + .seconds(5)))
        #expect(settling.isSettled(second, at: start + .seconds(6)))
    }

    @Test func aCardThatReplacedAnotherTakesNoClicksAtFirst() {
        let session = session()
        let start = ContinuousClock.now
        let first = AskSettling.Ask(session: ObjectIdentifier(session), request: .int(1))
        let second = AskSettling.Ask(session: ObjectIdentifier(session), request: .int(2))
        var turnover = AskTurnover()
        turnover.change(from: nil, to: first, within: .milliseconds(500), at: start)
        #expect(turnover.fresh == nil)
        turnover.change(from: first, to: second, within: .milliseconds(500), at: start + .seconds(5))
        #expect(turnover.fresh == second)
        turnover.settle()
        #expect(turnover.fresh == nil)
        // With a short gap in between, while the agent went on.
        turnover.change(from: second, to: nil, within: .milliseconds(500), at: start + .seconds(8))
        turnover.change(from: nil, to: first, within: .milliseconds(500), at: start + .milliseconds(8200))
        #expect(turnover.fresh == first)
        turnover.change(from: first, to: nil, within: .milliseconds(500), at: start + .seconds(10))
        turnover.change(from: nil, to: second, within: .milliseconds(500), at: start + .seconds(11))
        #expect(turnover.fresh == nil)
    }

    @Test func aFreshOrHeldKeyDoesNotAnswerAPermission() {
        var context = ComposerKeyContext(isAgentReplying: true, canAllowPermission: true, canRejectPermission: true, isAskSettled: false)
        #expect(ComposerKeys.action(for: .newline(modified: false), in: context) == .swallow)
        #expect(ComposerKeys.action(for: .escape, in: context) == .swallow)
        context.isAskSettled = true
        context.isRepeat = true
        #expect(ComposerKeys.action(for: .newline(modified: false), in: context) == .swallow)
        #expect(ComposerKeys.action(for: .escape, in: context) == .swallow)
        // Esc held after it answered the last card must not go on to stop the turn.
        context.canRejectPermission = false
        #expect(ComposerKeys.action(for: .escape, in: context) == .swallow)
        context.isRepeat = false
        #expect(ComposerKeys.action(for: .escape, in: context) == .cancelTurn)
    }

    @Test func aCardSaysWhatItAsks() {
        let edit = ChatPreviewSamples.editPermissionRequest
        #expect(edit.announcement(agentName: "Claude Code", subagentTitle: nil, workingDirectory: "/Users/me/Projects/Acme")
            == "Claude Code wants to edit a file, Sources/Login/LoginViewModel.swift")
        #expect(edit.announcement(agentName: "Claude Code", subagentTitle: "Fix login", workingDirectory: "/Users/me/Projects/Acme")
            == "Claude Code wants to edit a file, From subagent Fix login, Sources/Login/LoginViewModel.swift")
        var question = ChatPreviewSamples.choiceQuestion
        question.message = " Which one? "
        #expect(question.announcement(agentName: "Codex", subagentTitle: nil, draft: QuestionDraft(question)) == "Codex asks: Which one?")
        var several = ChatPreviewSamples.severalQuestions
        several.message = "A few questions"
        #expect(several.announcement(agentName: "Codex", subagentTitle: nil, draft: QuestionDraft(several))
            == "Codex asks: A few questions, Database, question 1 of 3: Which database should the app use?")
    }
}
