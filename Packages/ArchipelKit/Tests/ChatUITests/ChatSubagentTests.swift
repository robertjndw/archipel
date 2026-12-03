@testable import ACPKit
import AgentKit
import ArchipelCore
@testable import ChatUI
import Foundation
import Testing

/// Subagents the protocol exposes as sessions of their own, driven through a scripted agent.
/// The wire is hand-written from the v1 subagents page, not recorded.
@MainActor
struct ChatSubagentTests {
    private func announce(_ agent: ScriptedAgent, _ child: String, on parent: String = "s-new", _ fields: String = #","state":{"state":"running"}"#) throws {
        try agent.update(parent, #"{"sessionUpdate":"subagent_update","sessionId":"\#(child)"\#(fields)}"#)
    }

    private func call(_ agent: ScriptedAgent, _ id: String, in session: String, status: String = "in_progress", extra: String = "") throws {
        try agent.update(session, #"{"sessionUpdate":"tool_call","toolCallId":"\#(id)","title":"Call \#(id)","kind":"execute","status":"\#(status)"\#(extra)}"#)
    }

    private func outcome(_ agent: ScriptedAgent, _ id: JSONRPCID) -> String? {
        guard case let .success(value)? = agent.response(to: id) else { return nil }
        return value["outcome"]?["outcome"]?.stringValue ?? value["action"]?.stringValue
    }

    private func startedTurn() async throws -> (ChatHarness, ScriptedAgent, JSONRPCID) {
        let harness = ChatHarness(features: [.elicitationForm, .subagents])
        try await harness.start()
        let agent = try harness.agent()
        let prompt = try await harness.send("Go")
        return (harness, agent, prompt)
    }

    // MARK: Requests

    @Test func aChildsPermissionRequestIsShownAttributedAndAnsweredForIt() async throws {
        let (harness, agent, _) = try await startedTurn()
        try announce(agent, "c1")
        try call(agent, "x", in: "c1")
        try agent.requestPermission(id: .int(7), sessionId: "c1", toolCall: ["toolCallId": "x"])
        try await waitUntil("the card shows") { harness.session.permissionRequests.count == 1 }

        let request = try #require(harness.session.permissionRequests.first)
        #expect(request.subagentID == "c1")
        #expect(request.toolCall.title == "Call x")
        #expect(harness.session.transcript.toolCall(id: "x") == nil)
        await harness.session.respond(to: request, optionId: "reject")
        try await waitUntil("it is answered") { agent.response(to: .int(7)) != nil }
        #expect(agent.response(to: .int(7)) == .success(["outcome": ["outcome": "selected", "optionId": "reject"]]))
        #expect(harness.session.transcript.toolCall(id: "x", in: "c1")?.status == .cancelled)
        await harness.session.shutDown()
    }

    @Test func aRequestForACallTheChildNeverAnnouncedGetsARowInItsTranscript() async throws {
        let (harness, agent, _) = try await startedTurn()
        try announce(agent, "c1")
        try agent.requestPermission(id: .int(7), sessionId: "c1", toolCall: ["toolCallId": "y", "title": "Run it"])
        try await waitUntil("the card shows") { harness.session.permissionRequests.count == 1 }
        #expect(harness.session.transcript.toolCall(id: "y", in: "c1")?.title == "Run it")
        #expect(harness.session.transcript.items.count == 1, "only the prompt")
        await harness.session.shutDown()
    }

    @Test func aChildsQuestionIsShownAttributedAndAnsweredForIt() async throws {
        let (harness, agent, _) = try await startedTurn()
        try announce(agent, "c1")
        try agent.requestForm(id: .int(8), sessionId: "c1", properties: #"{"a":{"type":"string"}}"#)
        try await waitUntil("the question shows") { harness.session.elicitations.count == 1 }

        let question = try #require(harness.session.elicitations.first)
        #expect(question.subagentID == "c1")
        let child = try #require(harness.session.transcript.transcript(ofSubagent: "c1"))
        #expect(child.items.map(\.id) == ["subagent:c1/question-0"])
        await harness.session.decline(question)
        try await waitUntil("it is answered") { agent.response(to: .int(8)) != nil }
        #expect(outcome(agent, .int(8)) == "decline")
        #expect(harness.session.transcript.question(id: "subagent:c1/question-0")?.outcome == .declined)
        await harness.session.shutDown()
    }

    @Test func requestsForAnUnknownSessionAreAnsweredNotDropped() async throws {
        let (harness, agent, _) = try await startedTurn()
        try agent.requestPermission(id: .int(9), sessionId: "stranger", toolCall: ["toolCallId": "z"])
        try agent.requestForm(id: .int(10), sessionId: "stranger", properties: #"{"a":{"type":"string"}}"#)
        try await waitUntil("both are answered") { agent.response(to: .int(9)) != nil && agent.response(to: .int(10)) != nil }
        #expect(outcome(agent, .int(9)) == "cancelled")
        #expect(outcome(agent, .int(10)) == "cancel")
        #expect(harness.session.permissionRequests.isEmpty)
        #expect(harness.session.elicitations.isEmpty)
        await harness.session.shutDown()
    }

    /// The protocol leaves a child's requests to the user until the child itself reports that
    /// its work was cancelled; stopping the parent alone does not resolve them.
    @Test func stoppingTheTurnAnswersTheChildsRequestsOnceItReportsCancelled() async throws {
        let (harness, agent, _) = try await startedTurn()
        try announce(agent, "c1")
        try agent.requestPermission(id: .int(1), sessionId: "s-new", toolCall: ["toolCallId": "own"])
        try agent.requestPermission(id: .int(2), sessionId: "c1", toolCall: ["toolCallId": "x"])
        try agent.requestForm(id: .int(3), sessionId: "c1", properties: #"{"a":{"type":"string"}}"#)
        try await waitUntil("all show") { harness.session.pendingRequestCount == 3 }

        await harness.session.cancel()
        try await waitUntil("the own one is answered") { agent.response(to: .int(1)) != nil }
        #expect(outcome(agent, .int(1)) == "cancelled")
        #expect(harness.session.permissionRequests.map(\.id) == [.int(2)])
        #expect(harness.session.elicitations.map(\.id) == [.int(3)])
        #expect(agent.notifications(ACPMethod.sessionCancel).map { $0["sessionId"] } == ["s-new"])

        try announce(agent, "c1", #","state":{"state":"idle","stopReason":"cancelled"}"#)
        try await waitUntil("the child's are answered") { agent.response(to: .int(2)) != nil && agent.response(to: .int(3)) != nil }
        #expect(outcome(agent, .int(2)) == "cancelled")
        #expect(outcome(agent, .int(3)) == "cancel")
        #expect(!harness.session.isAwaitingUser)
        #expect(harness.session.transcript.question(id: "subagent:c1/question-0")?.outcome == .cancelled)
        await harness.session.shutDown()
    }

    @Test func theTurnsEndLeavesARunningChildsRequestOpen() async throws {
        let (harness, agent, prompt) = try await startedTurn()
        try announce(agent, "c1")
        try call(agent, "x", in: "c1")
        try agent.requestPermission(id: .int(1), sessionId: "s-new", toolCall: ["toolCallId": "own"])
        try agent.requestPermission(id: .int(2), sessionId: "c1", toolCall: ["toolCallId": "x"])
        try await waitUntil("both show") { harness.session.permissionRequests.count == 2 }
        try agent.finishPrompt(prompt)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }

        try await waitUntil("the own one is answered") { agent.response(to: .int(1)) != nil }
        #expect(harness.session.permissionRequests.map(\.id) == [.int(2)])
        #expect(agent.response(to: .int(2)) == nil)
        #expect(harness.session.transcript.toolCall(id: "x", in: "c1")?.status == .inProgress)

        let request = try #require(harness.session.permissionRequests.first)
        await harness.session.respond(to: request, optionId: "allow")
        try await waitUntil("it is answered") { agent.response(to: .int(2)) != nil }
        #expect(outcome(agent, .int(2)) == "selected")
        await harness.session.shutDown()
    }

    // MARK: Cancelling a child

    @Test func cancelSubagentSendsTheChildsCancelOnlyWhenItIsAllowed() async throws {
        let (harness, agent, _) = try await startedTurn()
        try announce(agent, "c1")
        try agent.requestPermission(id: .int(2), sessionId: "c1", toolCall: ["toolCallId": "x"])
        try await waitUntil("the card shows") { harness.session.permissionRequests.count == 1 }

        await harness.session.cancelSubagent("c1")
        await harness.session.cancelSubagent("nobody")
        #expect(harness.session.permissionRequests.count == 1)

        try announce(agent, "c1", #","capabilities":{"cancel":{}}"#)
        try await waitUntil("it may be cancelled") { harness.session.subagents.first?.canCancel == true }
        await harness.session.cancelSubagent("c1")
        try await waitUntil("the cancel arrives") { !agent.notifications(ACPMethod.sessionCancel).isEmpty }
        #expect(agent.notifications(ACPMethod.sessionCancel).map { $0["sessionId"] } == ["c1"])
        #expect(outcome(agent, .int(2)) == "cancelled")
        #expect(harness.session.permissionRequests.isEmpty)
        #expect(harness.session.isTurnRunning, "the parent's turn goes on")
        await harness.session.shutDown()
    }

    // MARK: Background work

    @Test func aChildIsReportedOnceUnderItsOwnIdWhileItRuns() async throws {
        let (harness, agent, _) = try await startedTurn()
        try announce(agent, "c1")
        try await waitUntil("it starts") { harness.agentEvents.contains(.subagentStarted(id: "c1")) }
        #expect(harness.session.transcript.backgroundWork.map(\.toolCallId) == ["subagent:c1"])

        try call(agent, "x", in: "c1")
        try await waitUntil("its step is heard of") { harness.agentEvents.contains(.subagentActivity(id: "c1")) }
        try announce(agent, "c1", #","state":{"state":"idle","stopReason":"end_turn"}"#)
        try await waitUntil("it finishes") { harness.agentEvents.contains(.subagentFinished(id: "c1")) }
        #expect(harness.agentEvents.filter { $0 == .subagentStarted(id: "c1") }.count == 1)
        #expect(harness.session.transcript.backgroundWork.isEmpty)
        await harness.session.shutDown()
    }

    /// A subagent call is announced first, the child after it, and the call's `session` content
    /// links them a few updates later, possibly in a later batch. The owner hears of one
    /// subagent, under the call's id, from start to finish.
    @Test func noDoubleStartOrFinishAroundALateLink() async throws {
        let (harness, agent, _) = try await startedTurn()
        try call(agent, "launch", in: "s-new", extra: #","_meta":{"claudeCode":{"toolName":"Agent"}}"#)
        try await waitUntil("the call starts it") { harness.agentEvents.contains(.subagentStarted(id: "launch")) }

        try announce(agent, "c1")
        try await waitUntil("the child is known") { harness.session.subagents.count == 1 }
        #expect(harness.session.transcript.backgroundWork.map(\.toolCallId) == ["launch"])

        try agent.update("s-new", #"{"sessionUpdate":"tool_call_update","toolCallId":"launch","content":[{"type":"session","sessionId":"c1"}]}"#)
        try await waitUntil("the call links to it") { harness.session.subagents.first?.toolCallId == "launch" }
        #expect(harness.session.transcript.backgroundWork.map(\.toolCallId) == ["subagent:c1"])

        try call(agent, "x", in: "c1")
        try announce(agent, "c1", #","state":{"state":"idle","stopReason":"end_turn"}"#)
        try await waitUntil("it finishes") { harness.agentEvents.contains(.subagentFinished(id: "launch")) }
        let subagentEvents = harness.agentEvents.filter {
            switch $0 {
            case .subagentStarted, .subagentFinished: true
            default: false
            }
        }
        #expect(subagentEvents == [.subagentStarted(id: "launch"), .subagentFinished(id: "launch")])
        await harness.session.shutDown()
    }

    @Test func theRowsShowTheChildUnderItsCallAndNothingTwice() async throws {
        let (harness, agent, prompt) = try await startedTurn()
        try call(agent, "launch", in: "s-new", extra: #","_meta":{"claudeCode":{"toolName":"Agent"}}"#)
        try call(agent, "meta", in: "s-new", extra: #","_meta":{"claudeCode":{"toolName":"Read","parentToolUseId":"launch"}}"#)
        try announce(agent, "c1")
        try agent.update("s-new", #"{"sessionUpdate":"tool_call_update","toolCallId":"launch","content":[{"type":"session","sessionId":"c1"}]}"#)
        try call(agent, "x", in: "c1")
        try agent.agentText("s-new", "Done.")
        try agent.finishPrompt(prompt)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }

        let rows = ChatRow.rows(for: harness.session.transcript, isTurnRunning: false)
        guard case let .tools(_, calls, steps, _) = rows[1] else {
            Issue.record("expected a tool group, got \(rows)")
            return
        }
        #expect(calls.map(\.toolCallId) == ["launch"])
        #expect(steps["launch"]?.map(\.toolCallId) == ["x"])
        #expect(harness.session.transcript.stepCalls()["launch"]?.map(\.toolCallId) == ["x"])
        await harness.session.shutDown()
    }

    // MARK: Advertising

    @Test func onlyAgentsKnownToExposeSubagentsAreToldTheChatTakesThem() {
        #expect(ClientFeatures.chat(for: ClaudeAdapter().acp!).contains(.subagents))
        #expect(ClientFeatures.chat(for: CodexAdapter().acp!).contains(.subagents))
        #expect(!ClientFeatures.chat(for: OpenCodeAdapter().acp!).contains(.subagents))
        #expect(!ClientFeatures.chat.contains(.subagents))
        #expect(ClientFeatures.chat(for: OpenCodeAdapter().acp!) == .chat)
    }

    @Test func theSubagentsCapabilityGoesOutWhenAsked() async throws {
        let harness = ChatHarness(features: [.subagents])
        try await harness.start()
        let agent = try harness.agent()
        let capabilities = try #require(agent.requests(ACPMethod.initialize).first?.params["clientCapabilities"])
        #expect(capabilities["subagents"] == [:])
        await harness.session.shutDown()
    }
}
