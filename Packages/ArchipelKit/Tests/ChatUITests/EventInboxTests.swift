import ACPKit
@testable import ChatUI
import Foundation
import Testing

struct EventInboxTests {
    private let time = Locked(ContinuousClock.now)

    private func inbox() -> EventInbox {
        EventInbox(textInterval: .milliseconds(33)) { [time] in time.withLock { $0 } }
    }

    private func wait(_ milliseconds: Int) {
        time.withLock { $0 += .milliseconds(milliseconds) }
    }

    private func text(_ text: String) -> ACPEvent {
        .sessionUpdate(SessionNotification(sessionId: "s", update: .agentMessageChunk(ContentChunk(content: .text(text)))))
    }

    private let end = ACPEvent.promptFinished(sessionId: "s", result: .success(PromptResponse(stopReason: .endTurn)))

    @Test func textRightAfterTextIsDelayed() {
        let inbox = inbox()
        #expect(inbox.append(text("a")) == .drain)
        #expect(inbox.append(text("b")) == .nothing)
        #expect(inbox.takeAll() == [text("a"), text("b")])
        wait(13)
        #expect(inbox.append(text("c")) == .drainAfter(.milliseconds(20)))
        #expect(inbox.holdsText)
        #expect(inbox.append(text("d")) == .nothing)
        wait(20)
        #expect(inbox.takeAll() == [text("c"), text("d")])
        #expect(!inbox.holdsText)
        wait(33)
        #expect(inbox.append(text("e")) == .drain)
    }

    @Test func otherEventsDrainAtOnceWithEarlierText() {
        let others: [ACPEvent] = [
            end, .closed(.endOfStream), .permissionRequestWithdrawn(id: .int(1)), .caughtUp,
            .sessionUpdate(SessionNotification(sessionId: "s", update: .toolCall(ToolCall(toolCallId: "t", title: "t")))),
            .sessionUpdate(SessionNotification(sessionId: "s", update: .agentMessageChunk(ContentChunk(content: .image(data: "", mimeType: "image/png", uri: nil))))),
        ]
        for other in others {
            let inbox = inbox()
            _ = inbox.append(text("a"))
            _ = inbox.takeAll()
            #expect(inbox.append(text("b")) != .drain)
            #expect(inbox.append(other) == .drain)
            #expect(inbox.append(text("c")) == .nothing)
            #expect(inbox.takeAll() == [text("b"), other, text("c")])
            // The delayed drain still runs, but finds nothing.
            #expect(inbox.takeAll().isEmpty)
            #expect(inbox.append(text("d")) == .drain)
        }
    }

    /// A remote agent only continues once its output was acknowledged.
    @Test func readsAreAcknowledgedWhileTextWaits() {
        let inbox = inbox()
        #expect(inbox.append(.read(bytes: 10)) == .drain)
        _ = inbox.append(text("a"))
        #expect(inbox.takeAll() == [.read(bytes: 10), text("a")])
        #expect(inbox.append(text("b")) == .drainAfter(.milliseconds(33)))
        #expect(inbox.append(.read(bytes: 10)) == .confirmRead)
        #expect(inbox.append(.read(bytes: EventInbox.confirmedBytesLimit)) == .drain)
        #expect(inbox.takeAll() == [text("b"), .read(bytes: EventInbox.confirmedBytesLimit)])
    }
}

/// Uses a very long delay, so queued text only shows up when something else flushes it.
@MainActor
struct ChatHeldTextTests {
    private func harness() async throws -> (ChatHarness, ScriptedAgent, JSONRPCID) {
        let harness = ChatHarness(timing: ChatSession.Timing(request: .seconds(40), loadSession: .seconds(40), cancelGrace: .seconds(40), textInterval: .seconds(400)))
        try await harness.start()
        let id = try await harness.send("Hi")
        let agent = try harness.agent()
        try agent.agentText("s-new", "One")
        try await waitUntil("the first text shows") { harness.session.lastAgentText == "One" }
        try agent.agentText("s-new", " two")
        try await waitUntil("the second text waits") { harness.session.inbox?.holdsText == true }
        #expect(harness.session.lastAgentText == "One")
        return (harness, agent, id)
    }

    @Test func textIsShownWhenTheTurnEnds() async throws {
        let (harness, agent, id) = try await harness()
        try agent.finishPrompt(id)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.session.lastAgentText == "One two")
        #expect(harness.agentEvents.last == .turnFinished(message: "One two"))
    }

    @Test func textIsShownWhenTheAgentExits() async throws {
        let (harness, agent, _) = try await harness()
        agent.close()
        try await waitUntil("the chat ends") { harness.session.phase.ending != nil }
        #expect(harness.session.lastAgentText == "One two")
    }

    @Test func textIsKeptWhenTheChatIsClosed() async throws {
        let (harness, _, _) = try await harness()
        harness.session.terminateNow()
        #expect(harness.session.lastAgentText == "One two")
    }

    @Test func aNewPromptComesAfterWaitingText() async throws {
        let (harness, agent, id) = try await harness()
        try agent.finishPrompt(id)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        // Sent between two turns, like after a background task.
        try agent.agentText("s-new", "Three")
        try await waitUntil("the text shows") { harness.session.lastAgentText == "Three" }
        try agent.agentText("s-new", " four")
        try await waitUntil("the rest waits") { harness.session.inbox?.holdsText == true }
        harness.session.draft = "Next"
        #expect(harness.session.send())
        let texts = harness.session.transcript.items.suffix(2).map { item -> String in
            switch item {
            case let .agentMessage(message), let .userMessage(message): message.text
            default: ""
            }
        }
        #expect(texts == ["Three four", "Next"])
    }

    /// Blocks the main thread on purpose, so that what the agent just said stays in the inbox.
    private func holdUntilPromoted(_ session: ChatSession) throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while session.inbox?.holdsText == true {
            try #require(ContinuousClock.now < deadline)
            usleep(500)
        }
    }

    private func texts(_ session: ChatSession) -> [String] {
        session.transcript.items.compactMap { item in
            switch item {
            case let .agentMessage(message), let .userMessage(message): message.text
            default: nil
            }
        }
    }

    /// The event behind the text schedules a drain at once, but it hasn't run yet.
    @Test func aNewPromptComesAfterTextWithAnotherEventBehindIt() async throws {
        let (harness, agent, id) = try await harness()
        try agent.finishPrompt(id)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        try agent.agentText("s-new", "Three", messageId: "m")
        try await waitUntil("the text shows") { harness.session.lastAgentText == "Three" }
        try agent.agentText("s-new", " four", messageId: "m")
        try await waitUntil("the rest waits") { harness.session.inbox?.holdsText == true }
        try agent.update("s-new", #"{"sessionUpdate":"usage_update","used":10,"size":100}"#)
        try holdUntilPromoted(harness.session)
        harness.session.draft = "Next"
        #expect(harness.session.send())
        #expect(texts(harness.session).suffix(2) == ["Three four", "Next"])
        #expect(harness.session.transcript.usage?.used == 10)
        #expect(harness.session.isTurnRunning)
    }

    /// The last event in the inbox is the agent's end.
    @Test func aPromptForAnAgentThatJustEndedStaysInTheComposer() async throws {
        let (harness, agent, id) = try await harness()
        try agent.finishPrompt(id)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        try agent.agentText("s-new", "Three")
        try await waitUntil("the text shows") { harness.session.lastAgentText == "Three" }
        try agent.agentText("s-new", " four")
        try await waitUntil("the rest waits") { harness.session.inbox?.holdsText == true }
        agent.close()
        try holdUntilPromoted(harness.session)
        #expect(harness.session.canSend == false)
        harness.session.draft = "Next"
        #expect(harness.session.canSend)
        #expect(!harness.session.send())
        #expect(harness.session.draft == "Next")
        #expect(harness.session.phase.ending != nil)
        #expect(texts(harness.session).last == "Three four")
        #expect(!harness.session.isTurnRunning)
    }

    /// The chat doesn't know yet that the turn has failed. A prompt sent now goes back with the queue.
    @Test func aPromptSentBehindATurnThatJustFailedIsGivenBack() async throws {
        let (harness, agent, id) = try await harness()
        harness.session.draft = "Queued"
        #expect(harness.session.send())
        try agent.failPrompt(id, code: -32603, message: "Rate limit")
        try holdUntilPromoted(harness.session)
        harness.session.draft = "Another"
        #expect(harness.session.send())
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.session.draft == "Queued\n\nAnother")
        #expect(harness.session.queuedPrompts.isEmpty)
        #expect(agent.requests(ACPMethod.sessionPrompt).count == 1)
    }

    /// The turn is over and the queued prompt is about to go out.
    @Test func aPromptDoesNotOvertakeTheQueue() async throws {
        let (harness, agent, id) = try await harness()
        harness.session.draft = "Queued"
        #expect(harness.session.send())
        try agent.finishPrompt(id)
        try holdUntilPromoted(harness.session)
        harness.session.drainEvents()
        try #require(!harness.session.isTurnRunning && harness.session.queuedPrompts.count == 1)
        harness.clearEvents()
        harness.session.draft = "Another"
        #expect(harness.session.send())
        #expect(harness.session.queuedPrompts.map(\.text) == ["Another"])
        for (index, text) in ["Queued", "Another"].enumerated() {
            try await waitUntil("\(text) arrives") { agent.requests(ACPMethod.sessionPrompt).count == index + 2 }
            let request = try #require(agent.requests(ACPMethod.sessionPrompt).last)
            #expect(request.params["prompt"] == [["type": "text", "text": .string(text)]])
            // Not reported as finished while prompts are left.
            #expect(!harness.agentEvents.contains { if case .turnFinished = $0 { true } else { false } })
            try agent.finishPrompt(request.id)
        }
        try await waitUntil("it is reported") { harness.agentEvents.contains { if case .turnFinished = $0 { true } else { false } } }
        #expect(harness.session.queuedPrompts.isEmpty && harness.session.draft.isEmpty)
    }
}
