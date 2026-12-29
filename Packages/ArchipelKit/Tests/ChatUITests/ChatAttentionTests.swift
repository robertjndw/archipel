import ACPKit
import ArchipelCore
@testable import ChatUI
import Foundation
import Testing

/// What the sidebar and the notifications make of a chat: its events, folded the way the app does.
@MainActor
@Suite(.timeLimit(.minutes(3)))
struct ChatAttentionTests {
    private static let features: ClientFeatures = [.elicitationForm, .elicitationURL]

    private func started() async throws -> (ChatHarness, ScriptedAgent) {
        let harness = ChatHarness(features: Self.features)
        try await harness.start()
        return (harness, try harness.agent())
    }

    private func activity(_ harness: ChatHarness) -> SessionActivity {
        var activity = SessionActivity()
        activity.apply(.launched, isBeingViewed: false)
        for case let .agent(event) in harness.events { activity.apply(event, isBeingViewed: false) }
        return activity
    }

    private func ask(_ agent: ScriptedAgent, _ id: JSONRPCID, _ title: String, in session: String = "s-new") throws {
        try agent.requestPermission(id: id, sessionId: session, toolCall: ["toolCallId": .string("call-\(id)"), "title": .string(title), "kind": "execute"])
    }

    private func toolCall(_ agent: ScriptedAgent, _ id: String) throws {
        try agent.update("s-new", #"{"sessionUpdate":"tool_call","toolCallId":"\#(id)","title":"Read","kind":"read","status":"in_progress"}"#)
    }

    // MARK: Which request is meant

    @Test func aNotificationNamesTheRequestItsAnswerGoesTo() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Clean up")
        try ask(agent, .int(0), "rm -rf build")
        try ask(agent, .string("0"), "ls")
        try await waitUntil("both show") { harness.session.permissionRequests.count == 2 }

        let shown = try #require(activity(harness).pendingRequest)
        #expect(shown.summary == "rm -rf build")
        guard case let .permission(request)? = harness.session.openRequest(shown.id) else { Issue.record("The request is not open"); return }
        #expect(request.id == .int(0))
        #expect(harness.session.pendingRequest == .permission(request))

        await harness.session.respond(to: request, optionId: "allow")
        let next = try #require(activity(harness).pendingRequest)
        #expect(next.summary == "ls")
        #expect(harness.session.openRequest(next.id)?.id == .string("0"))
        // The answered one can't be reached any more, by whatever still shows it.
        #expect(harness.session.openRequest(shown.id) == nil)
        #expect(harness.session.openRequest(nil) == nil)
        await harness.session.shutDown()
    }

    // MARK: Waiting

    @Test func otherWorkDoesNotEndTheWait() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Go")
        try ask(agent, .int(0), "make")
        try await waitUntil("it shows") { harness.session.permissionRequests.count == 1 }
        // Past the interval in which activity is held back anyway.
        harness.session.lastActivityReport = nil
        try toolCall(agent, "other")
        try await waitUntil("the call arrives") { harness.session.transcript.toolCall(id: "other") != nil }
        #expect(activity(harness).status == .needsAttention(.permission))

        await harness.session.respond(to: try #require(harness.session.permissionRequests.first), optionId: "allow")
        #expect(activity(harness).status == .working)
        await harness.session.shutDown()
    }

    @Test func aWithdrawnRequestEndsTheWait() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Go")
        try ask(agent, .int(0), "make")
        try agent.requestForm(id: .int(1), message: "Which?", properties: #"{"a":{"type":"string"}}"#)
        try await waitUntil("both show") { harness.session.pendingRequestCount == 2 }
        try agent.withdraw(.int(0))
        try await waitUntil("one is gone") { harness.session.pendingRequestCount == 1 }
        #expect(activity(harness).status == .needsAttention(.question))
        #expect(activity(harness).pendingRequest?.summary == "Which?")
        try agent.withdraw(.int(1))
        try await waitUntil("both are gone") { harness.session.pendingRequestCount == 0 }
        #expect(activity(harness).status == .working)
        await harness.session.shutDown()
    }

    @Test func aSubagentsRequestOutlivesTheTurn() async throws {
        let (harness, agent) = try await started()
        let prompt = try await harness.send("Go")
        try agent.update("s-new", #"{"sessionUpdate":"subagent_update","sessionId":"child","name":"Child","state":{"state":"running"}}"#)
        try await waitUntil("the subagent shows") { !harness.session.subagents.isEmpty }
        try ask(agent, .int(0), "make", in: "child")
        try await waitUntil("it shows") { harness.session.permissionRequests.count == 1 }
        try agent.finishPrompt(prompt)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(activity(harness).status == .needsAttention(.permission))
        await harness.session.respond(to: try #require(harness.session.permissionRequests.first), optionId: "allow")
        #expect(activity(harness).status == .finished)
        await harness.session.shutDown()
    }

    // MARK: Stopping

    @Test func aStoppedTurnIsNoResult() async throws {
        let (harness, agent) = try await started()
        let first = try await harness.send("Test it")
        try agent.agentText("s-new", "All tests pass")
        try agent.finishPrompt(first)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(activity(harness).lastMessage == "All tests pass")

        let second = try await harness.send("Now rewrite it")
        await harness.session.cancel()
        try agent.finishPrompt(second, stopReason: "cancelled")
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.agentEvents.last == .turnInterrupted)
        let stopped = activity(harness)
        #expect(stopped.status == .finished)
        #expect(!stopped.completedTurn && !stopped.unread)
        await harness.session.shutDown()
    }

    @Test func aStopLeavesBackgroundSubagentsRunning() async throws {
        let (harness, agent) = try await started()
        let prompt = try await harness.send("Go")
        try agent.update("s-new", #"{"sessionUpdate":"tool_call","toolCallId":"bg","title":"Agent","status":"completed","rawInput":{"run_in_background":true},"_meta":{"claudeCode":{"toolName":"Agent","toolResponse":{"isAsync":true,"agentId":"a1","status":"async_launched"}}}}"#)
        try await waitUntil("it is reported") { activity(harness).subagents.count == 1 }
        await harness.session.cancel()
        try agent.finishPrompt(prompt, stopReason: "cancelled")
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.agentEvents.contains(.turnInterrupted))
        #expect(activity(harness).subagents.count == 1)
        await harness.session.shutDown()
    }

    @Test func requestsAfterAStopAreAnsweredWithoutAsking() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Go")
        await harness.session.cancel()
        harness.clearEvents()
        try ask(agent, .int(0), "make")
        try agent.requestForm(id: .int(1), properties: #"{"a":{"type":"string"}}"#)
        try await waitUntil("both are answered") { agent.responses.count == 2 }
        #expect(agent.response(to: .int(0)) == .success(["outcome": ["outcome": "cancelled"]]))
        #expect(agent.response(to: .int(1)) == .success(["action": "cancel"]))
        #expect(!harness.session.isAwaitingUser)
        #expect(!harness.agentEvents.contains { if case .attentionRequested = $0 { true } else { false } })
        await harness.session.shutDown()
    }

    // MARK: Results

    @Test func aTurnWithoutTextDoesNotRepeatAnOldReply() async throws {
        let (harness, agent) = try await started()
        let first = try await harness.send("Test it")
        try agent.agentText("s-new", "All tests pass")
        try agent.finishPrompt(first)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        let second = try await harness.send("Format it")
        try toolCall(agent, "format")
        try agent.finishPrompt(second)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.agentEvents.last == .turnFinished(message: nil))
        #expect(activity(harness).lastMessage == nil)
        await harness.session.shutDown()
    }

    // MARK: Replies

    @Test func aReplyAnswersAQuestionWithFreeText() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Go")
        try agent.requestForm(id: .int(0), properties: #"{"q":{"type":"string","oneOf":[{"const":"A","title":"A"}]},"q_custom":{"type":"string","title":"Other"}}"#)
        try await waitUntil("it shows") { harness.session.elicitations.count == 1 }
        // The turn is still running, so it can't go out as a prompt.
        #expect(!harness.session.send(text: "Something else"))
        guard case let .elicitation(question)? = harness.session.openRequest(activity(harness).pendingRequest?.id) else { Issue.record("The question is not open"); return }
        await harness.session.submit(question, values: try #require(question.values(forReply: "Something else")))
        try await waitUntil("the answer arrives") { agent.response(to: .int(0)) != nil }
        #expect(agent.response(to: .int(0)) == .success(["action": "accept", "content": ["q_custom": "Something else"]]))
        await harness.session.shutDown()
    }

    @Test(arguments: [
        // Two questions, one of which a reply would leave open.
        #"{"a":{"type":"string"},"b":{"type":"string"}}"#,
        #"{"a":{"type":"string"},"b":{"type":"boolean"}}"#,
        #"{"a":{"type":"string"},"b":{"type":"integer"}}"#,
        #"{"a":{"type":"string","oneOf":[{"const":"A","title":"A"}]},"b":{"type":"string","title":"Name"}}"#,
        #"{"a":{"type":"boolean"}}"#,
        #"{"a":{"type":"string"},"b":{"type":"boolean"},"c":{"type":"boolean"}}"#,
    ])
    func aFormWithoutOneFreeTextTakesNoReply(properties: String) async throws {
        let (harness, agent) = try await started()
        try await harness.send("Go")
        try agent.requestForm(id: .int(0), properties: properties)
        try await waitUntil("it shows") { harness.session.elicitations.count == 1 }
        let question = try #require(harness.session.elicitations.first)
        #expect(question.replyField == nil)
        #expect(question.values(forReply: "Yes") == nil)
        await harness.session.shutDown()
    }

    @Test func aReplyHasToFitTheField() {
        let field = ElicitationField(name: "name", isRequired: true, kind: .text(.init(maxLength: 3)))
        let question = ChatElicitation(id: .int(0), message: "Name?", content: .form(ElicitationSchema(fields: [field])))
        #expect(question.values(forReply: "abc") == ["name": .string("abc")])
        #expect(question.values(forReply: "abcd") == nil)
        let page = ChatElicitation(id: .int(1), message: "Sign in", content: .url(URL(string: "https://example.com")!, elicitationId: "e"))
        #expect(page.replyField == nil)
    }

    @Test func textThatCouldNotBeSentIsKeptBelowTheDraft() {
        let session = ChatSession(previewAgentName: "Agent", phase: .ready)
        session.addToDraft("One")
        session.addToDraft("Two")
        #expect(session.draft == "One\n\nTwo")
    }
}
