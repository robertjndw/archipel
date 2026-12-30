import ACPKit
import ArchipelCore
@testable import ChatUI
import Foundation
import Testing

@MainActor
@Suite(.timeLimit(.minutes(3)))
struct ChatSessionTests {
    private static let editCall = #"""
    {"sessionUpdate":"tool_call","toolCallId":"edit-1","title":"Edit a.swift","kind":"edit","status":"pending",
     "content":[{"type":"diff","path":"/repo/a.swift","oldText":"let a = 1","newText":"let a = 2"}]}
    """#

    // MARK: Starting

    @Test func startOpensANewSession() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        let new = try #require(agent.requests(ACPMethod.sessionNew).first)
        #expect(new.params["cwd"] == "/repo")
        #expect(harness.session.agentSessionID == "s-new")
        #expect(!harness.session.isAgentSessionIDConfirmed)
        #expect(!harness.session.isHistoryUnavailable)
        #expect(harness.session.agentInfo?.title == "Fake Agent")
        #expect(harness.events == [.agent(.sessionStarted)])
        await harness.session.shutDown()
    }

    @Test func installProgressShowsWhileStarting() async throws {
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let harness = ChatHarness(resolveLaunch: { progress in
            progress(.checkingRegistry)
            progress(.downloading(fraction: 0.5))
            for await _ in gate { break }
            progress(.done)
            return ChatLaunch(executable: URL(fileURLWithPath: "/usr/bin/true"))
        })
        let start = Task { await harness.session.start() }
        try await waitUntil("installing shows") {
            harness.session.phase == .starting(.installing(agentName: "Fake Agent", fraction: 0.5))
        }
        open.yield()
        await start.value
        #expect(harness.session.phase == .ready)
        await harness.session.shutDown()
    }

    @Test func launchErrorsBecomeTypedFailures() async throws {
        let harness = ChatHarness(resolveLaunch: { _ in throw ChatLaunchError.nodeMissing(agentName: "Codex") })
        await harness.session.start()
        let failure = try #require(harness.session.phase.failure)
        #expect(failure.reason == .nodeMissing)
        #expect(failure.title == "Node.js Is Required")
        #expect(harness.events == [.failed(failure)])
        #expect(harness.launchCount == 0)
    }

    @Test func unsupportedProtocolVersionFails() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(protocolVersion: 2))
        let harness = ChatHarness(script: script)
        await harness.session.start()
        #expect(harness.session.phase.failure?.reason == .unsupportedProtocolVersion(2))
    }

    @Test func agentQuittingWhileStartingFailsWithItsStderr() async throws {
        var script = ScriptedAgent.Script()
        // Never answered: the agent dies first.
        script.newSession = []
        let harness = ChatHarness(script: script, stderr: "line 1\nError: cannot find module 'x'\n")
        let start = Task { await harness.session.start() }
        let agent = try await {
            try await waitUntil("the agent is asked for a session") { harness.launchCount == 1 }
            return try harness.agent()
        }()
        try await waitUntil("session/new arrives") { !agent.requests(ACPMethod.sessionNew).isEmpty }
        agent.close()
        await start.value
        let failure = try #require(harness.session.phase.failure)
        #expect(failure.reason == .couldNotStart)
        #expect(failure.message == "Fake Agent quit while starting.")
        #expect(failure.details == "line 1\nError: cannot find module 'x'")
    }

    // MARK: A full turn

    @Test func fullTurnReportsEventsInOrder() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        let promptID = try await harness.send("Fix it")
        #expect(harness.session.isTurnRunning)
        #expect(harness.session.draft.isEmpty)
        #expect(harness.session.transcript.readableItems == ["user: Fix it"])

        try agent.update("s-new", #"{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Looking"}}"#)
        try agent.update("s-new", Self.editCall)
        try agent.requestPermission(id: .int(0), sessionId: "s-new", toolCall: ["toolCallId": "edit-1"])
        try await waitUntil("the permission request shows") { harness.session.permissionRequests.count == 1 }
        let request = try #require(harness.session.permissionRequests.first)
        await harness.session.respond(to: request, optionId: "allow")
        try agent.update("s-new", #"{"sessionUpdate":"tool_call_update","toolCallId":"edit-1","status":"completed"}"#)
        try agent.agentText("s-new", "Done.")
        try agent.finishPrompt(promptID)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }

        #expect(harness.agentEvents == [
            .sessionStarted,
            .promptSubmitted,
            .activity,
            .attentionRequested(.permission, message: "Edit a.swift", request: "0"),
            .activity,
            .turnFinished(message: "Done."),
        ])
        #expect(harness.events.contains(.agentSessionIDConfirmed("s-new")))
        #expect(harness.session.transcript.readableItems == [
            "user: Fix it", "thought: Looking", "tool edit-1 edit completed: Edit a.swift", "agent: Done.",
        ])
        #expect(harness.session.transcript.lastStopReason == .endTurn)
        let answer = try #require(agent.responses.first)
        #expect(answer.id == .int(0))
        #expect(answer.result == .success(["outcome": ["outcome": "selected", "optionId": "allow"]]))
        await harness.session.shutDown()
    }

    /// The updates Claude's agent sends for a shell and a subagent left in the background, as
    /// recorded from claude-agent-acp 0.113.
    @Test func backgroundShellsAndSubagentsAreReportedUntilTheyEnd() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        let promptID = try await harness.send("Go")
        func update(_ json: String) throws { try agent.update("s-new", json) }

        try update(#"{"sessionUpdate":"tool_call","toolCallId":"sh","title":"sleep 20","kind":"execute","status":"pending","_meta":{"claudeCode":{"toolName":"Bash"},"terminal_info":{"terminal_id":"sh"}}}"#)
        try update(#"{"sessionUpdate":"tool_call","toolCallId":"sub","title":"Read the README","kind":"think","status":"pending","_meta":{"claudeCode":{"toolName":"Agent"}}}"#)
        try update(#"{"sessionUpdate":"tool_call_update","toolCallId":"sub","_meta":{"claudeCode":{"toolName":"Agent","toolResponse":{"isAsync":true,"status":"async_launched"}}}}"#)
        try update(#"{"sessionUpdate":"tool_call_update","toolCallId":"sub","status":"completed","_meta":{"claudeCode":{"toolName":"Agent"}}}"#)
        try update(#"{"sessionUpdate":"tool_call_update","toolCallId":"sh","_meta":{"claudeCode":{"toolName":"Bash","toolResponse":{"backgroundTaskId":"b1"}}}}"#)
        try update(#"{"sessionUpdate":"tool_call_update","toolCallId":"sh","_meta":{"terminal_output":{"terminal_id":"sh","data":"Command running in background with ID: b1."}}}"#)
        try update(#"{"sessionUpdate":"tool_call_update","toolCallId":"sh","status":"completed","_meta":{"claudeCode":{"toolName":"Bash"}}}"#)
        try agent.agentText("s-new", "Started.")
        try agent.finishPrompt(promptID)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }

        // Both calls are finished, and what they started is not.
        #expect(harness.session.transcript.backgroundWork.map(\.toolCallId) == ["sh", "sub"])
        #expect(harness.session.transcript.toolCall(id: "sh")?.terminalOutput == "Command running in background with ID: b1.")
        #expect(harness.agentEvents.contains(.subagentStarted(id: "sub")))
        #expect(harness.agentEvents.contains(.backgroundTasksChanged([BackgroundTask(id: "b1")])))

        // The subagent works on after the turn, then hands its report back.
        harness.clearEvents()
        try update(#"{"sessionUpdate":"tool_call","toolCallId":"read","title":"Read README.md","kind":"read","status":"pending","_meta":{"claudeCode":{"toolName":"Read","parentToolUseId":"sub"}}}"#)
        try await waitUntil("the subagent's step is heard of") { harness.agentEvents.contains(.subagentActivity(id: "sub")) }
        try update(#"{"sessionUpdate":"tool_call","toolCallId":"back","title":"SubagentHandback","kind":"other","status":"pending","_meta":{"claudeCode":{"toolName":"SubagentHandback","parentToolUseId":"sub"}}}"#)
        try update(#"{"sessionUpdate":"tool_call_update","toolCallId":"back","status":"completed","_meta":{"claudeCode":{"toolName":"SubagentHandback","parentToolUseId":"sub"}}}"#)
        try await waitUntil("the subagent ends") { harness.agentEvents.contains(.subagentFinished(id: "sub")) }
        #expect(harness.session.transcript.backgroundWork.map(\.toolCallId) == ["sh"])

        // The shell's exit comes as an update of its own, without a code.
        try update(#"{"sessionUpdate":"tool_call_update","toolCallId":"sh","_meta":{"terminal_exit":{"terminal_id":"sh","exit_code":null,"signal":null}}}"#)
        try await waitUntil("the shell ends") { harness.agentEvents.contains(.backgroundTasksChanged([])) }
        #expect(harness.session.transcript.backgroundWork.isEmpty)

        // What the subagent did is with its call, not in the conversation.
        let rows = ChatRow.rows(for: harness.session.transcript.items, isTurnRunning: false)
        guard case let .tools(_, calls, steps, _) = rows[1] else {
            Issue.record("expected a tool group")
            return
        }
        #expect(calls.map(\.toolCallId) == ["sh", "sub"])
        #expect(steps["sub"]?.map(\.toolCallId) == ["read", "back"])
        await harness.session.shutDown()
    }

    /// Starts a chat and runs a first turn that leaves `launch` running in the background.
    private func chatWithWorkLeft(_ launch: [String], pickup: Duration = .seconds(60)) async throws -> (ChatHarness, ScriptedAgent) {
        let timing = ChatSession.Timing(
            request: .seconds(40), loadSession: .seconds(40), cancelGrace: .seconds(40), followUpQuiet: .seconds(30), followUpPickup: pickup, followUpSettle: .milliseconds(50)
        )
        let harness = ChatHarness(timing: timing)
        try await harness.start()
        let agent = try harness.agent()
        let promptID = try await harness.send("Go")
        for update in launch { try agent.update("s-new", update) }
        try agent.agentText("s-new", "Started.")
        try agent.finishPrompt(promptID)
        try await waitUntil("the turn ends") { harness.agentEvents.contains(.turnFinished(message: "Started.")) }
        return (harness, agent)
    }

    /// Applies `events` and checks that nothing looks finished before the last one.
    private func activity(after events: [AgentEvent], from start: SessionActivity = SessionActivity()) -> SessionActivity {
        var activity = start
        for (index, event) in events.enumerated() {
            activity.apply(event, isBeingViewed: false)
            if index < events.count - 1 { #expect(!activity.unread, "after \(event)") }
        }
        return activity
    }

    // Recorded from claude-agent-acp 0.113. The call completes right away and the end of the
    // workflow is never reported.
    private static let workflow = [
        #"{"sessionUpdate":"tool_call","toolCallId":"wf","title":"Workflow","kind":"other","status":"pending","_meta":{"claudeCode":{"toolName":"Workflow"}}}"#,
        #"{"sessionUpdate":"tool_call_update","toolCallId":"wf","_meta":{"claudeCode":{"toolResponse":{"status":"async_launched","taskId":"w1"},"toolName":"Workflow"}}}"#,
        #"{"sessionUpdate":"tool_call_update","toolCallId":"wf","status":"completed","_meta":{"claudeCode":{"toolName":"Workflow"}}}"#,
    ]
    private static let shell = [
        #"{"sessionUpdate":"tool_call","toolCallId":"sh","title":"npm run dev","kind":"execute","status":"pending","_meta":{"claudeCode":{"toolName":"Bash"}}}"#,
        #"{"sessionUpdate":"tool_call_update","toolCallId":"sh","status":"completed","_meta":{"claudeCode":{"toolResponse":{"backgroundTaskId":"b1"},"toolName":"Bash"}}}"#,
    ]
    private static let turnCost = #"{"sessionUpdate":"usage_update","used":50254,"size":1000000,"cost":{"amount":0.015,"currency":"USD"},"_meta":{"_claude/origin":{"kind":"task-notification"}}}"#

    @Test func aWorkflowHoldsTheResultUntilTheReplyAfterIt() async throws {
        let (harness, agent) = try await chatWithWorkLeft(Self.workflow)
        let held = activity(after: harness.agentEvents)
        #expect(held.showsProgress)
        #expect(!held.unread)

        harness.clearEvents()
        harness.session.backgroundTasksEnded([TaskEnd(id: "w1", date: Date(), wasStopped: false)])
        #expect(harness.agentEvents.first == .activity)
        try agent.agentText("s-new", "All good.")
        try agent.update("s-new", Self.turnCost)
        try await waitUntil("the reply counts as done") { harness.agentEvents.last == .turnFinished(message: "All good.") }
        let done = activity(after: harness.agentEvents, from: held)
        #expect(done.unread)
        #expect(!done.showsProgress)
        await harness.session.shutDown()
    }

    private static let openEdit = #"{"sessionUpdate":"tool_call","toolCallId":"e1","title":"Edit a.swift","kind":"edit","status":"in_progress"}"#
    private static let failedEdit = #"{"sessionUpdate":"tool_call_update","toolCallId":"e1","status":"failed"}"#

    @Test func aReplyWithoutAPromptShowsAsWorkAndCanBeStopped() async throws {
        let (harness, agent) = try await chatWithWorkLeft(Self.workflow)
        let session = harness.session
        #expect(!session.isAgentReplying)
        session.viewState.follow(session)
        session.backgroundTasksEnded([TaskEnd(id: "w1", date: Date(), wasStopped: false)])
        try agent.update("s-new", Self.openEdit)
        try await waitUntil("the edit shows") { session.transcript.toolCall(id: "e1") != nil }
        #expect(session.isAgentReplying)
        #expect(!session.isTurnRunning)
        try await waitUntil("the clock runs") { session.viewState.turnClock.anchor != nil }

        harness.clearEvents()
        await session.cancel()
        #expect(session.isCancelling)
        try await waitUntil("the agent hears of it") { agent.notifications(ACPMethod.sessionCancel).count == 1 }
        // The call is still open, so the agent has not stopped yet.
        try await Task.sleep(for: .milliseconds(150))
        #expect(session.isAgentReplying)
        try agent.update("s-new", Self.failedEdit)
        try await waitUntil("the reply is over") { !session.isAgentReplying }
        #expect(!session.isCancelling)
        #expect(harness.agentEvents == [.turnInterrupted])
        try await waitUntil("the clock stops") { session.viewState.turnClock.anchor == nil }
        await session.shutDown()
    }

    @Test func aReplyWithoutAPromptThatIgnoresStopEndsWithTheAgent() async throws {
        let timing = ChatSession.Timing(request: .seconds(40), loadSession: .seconds(40), cancelGrace: .milliseconds(100), followUpQuiet: .seconds(30), followUpSettle: .milliseconds(50))
        let harness = ChatHarness(timing: timing)
        try await harness.start()
        let (session, agent) = (harness.session, try harness.agent())
        let promptID = try await harness.send("Go")
        for update in Self.workflow { try agent.update("s-new", update) }
        try agent.finishPrompt(promptID)
        try await waitUntil("the turn ends") { !session.isTurnRunning }
        session.backgroundTasksEnded([TaskEnd(id: "w1", date: Date(), wasStopped: false)])
        try agent.update("s-new", Self.openEdit)
        try await waitUntil("the edit shows") { session.transcript.toolCall(id: "e1") != nil }
        await session.cancel()
        try await waitUntil("Stop works again") { session.isCancelIgnored }
        await session.cancel()
        #expect(session.phase.ending?.message == "Fake Agent was stopped.")
        #expect(!session.isAgentReplying && !session.isCancelling)
    }

    /// The subagent's card is the user's to answer, and the agent did stop.
    @Test func aSubagentsRequestDoesNotKeepAStoppedReplyOpen() async throws {
        let child = #"{"sessionUpdate":"subagent_update","sessionId":"child","name":"Child","state":{"state":"running"}}"#
        let (harness, agent) = try await chatWithWorkLeft(Self.workflow + [child])
        let session = harness.session
        try agent.agentText("s-new", "One more thing.")
        try await waitUntil("the reply shows") { session.isAgentReplying }
        try agent.requestPermission(id: .int(900), sessionId: "child", toolCall: ["toolCallId": "run-1", "title": "Run make", "kind": "execute"])
        try await waitUntil("the card shows") { !session.permissionRequests.isEmpty }
        await session.cancel()
        try await waitUntil("the reply is over") { !session.isAgentReplying }
        #expect(!session.isCancelling && !session.isCancelIgnored)
        #expect(session.permissionRequests.map(\.subagentID) == ["child"])
        await session.shutDown()
    }

    @Test func aPromptDuringAReplyWithoutOneGoesOutAtOnce() async throws {
        let (harness, _) = try await chatWithWorkLeft(Self.workflow)
        harness.session.backgroundTasksEnded([TaskEnd(id: "w1", date: Date(), wasStopped: false)])
        #expect(harness.session.isAgentReplying)
        try await harness.send("Never mind")
        #expect(harness.session.isTurnRunning && !harness.session.isReplyingUnprompted)
        await harness.session.shutDown()
    }

    /// The app only checks every few seconds, so a short reply can already be over.
    @Test func aReplyThatIsOverBeforeTheEndIsFoundIsNotWaitedForAgain() async throws {
        let (harness, agent) = try await chatWithWorkLeft(Self.workflow)
        let ended = Date()
        try agent.agentText("s-new", "All good.")
        try agent.update("s-new", Self.turnCost)
        try await waitUntil("the reply is over") { harness.agentEvents.last == .turnFinished(message: "All good.") }
        let held = activity(after: harness.agentEvents)
        #expect(!held.unread)

        harness.clearEvents()
        harness.session.backgroundTasksEnded([TaskEnd(id: "w1", date: ended, wasStopped: false)])
        #expect(harness.agentEvents == [.backgroundTasksChanged([])])
        #expect(activity(after: harness.agentEvents, from: held).unread)
        await harness.session.shutDown()
    }

    @Test func aStoppedWorkflowReleasesTheResultAtOnce() async throws {
        let (harness, _) = try await chatWithWorkLeft(Self.workflow)
        harness.clearEvents()
        harness.session.backgroundTasksEnded([TaskEnd(id: "w1", date: Date(), wasStopped: true)])
        #expect(harness.agentEvents == [.backgroundTasksChanged([])])
        await harness.session.shutDown()
    }

    /// A known server doesn't hold the result, so the reply itself has to.
    @Test func theReplyAfterATaskIsFollowedWhileAServerRuns() async throws {
        let (harness, agent) = try await chatWithWorkLeft(Self.shell + Self.workflow)
        harness.clearEvents()
        harness.session.backgroundTasksEnded([TaskEnd(id: "w1", date: Date(), wasStopped: false)])
        #expect(harness.agentEvents.first == .activity)
        try agent.agentText("s-new", "All good.")
        try agent.update("s-new", Self.turnCost)
        try await waitUntil("the reply counts as done") { harness.agentEvents.last == .turnFinished(message: "All good.") }
        await harness.session.shutDown()
    }

    /// Without another tool call Claude can't see the end in this turn, so it starts a new one.
    @Test func aTaskThatEndsDuringTheLastWordsHoldsTheTurnEnd() async throws {
        let (harness, agent) = try await chatWithWorkLeft(Self.shell)
        harness.clearEvents()
        let promptID = try await harness.send("Status?")
        try agent.update("s-new", #"{"sessionUpdate":"tool_call_update","toolCallId":"sh","_meta":{"terminal_exit":{"terminal_id":"sh","exit_code":null,"signal":null}}}"#)
        try await waitUntil("the shell ends") { harness.agentEvents.contains(.backgroundTasksChanged([])) }
        try agent.agentText("s-new", "Still running.")
        try agent.finishPrompt(promptID)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(!harness.agentEvents.contains(.turnFinished(message: "Still running.")))
        try agent.agentText("s-new", "Now it ended.")
        try agent.update("s-new", Self.turnCost)
        try await waitUntil("the reply counts as done") { harness.agentEvents.last == .turnFinished(message: "Now it ended.") }
        #expect(harness.agentEvents.count { if case .turnFinished = $0 { true } else { false } } == 1)
        await harness.session.shutDown()
    }

    /// Claude probably handled it in that turn already, so only a short wait follows.
    @Test func aWorkflowThatEndedDuringATurnIsNotWaitedForLong() async throws {
        let (harness, agent) = try await chatWithWorkLeft(Self.workflow, pickup: .milliseconds(400))
        let promptID = try await harness.send("Status?")
        let ended = Date()
        try agent.agentText("s-new", "It is done.")
        try agent.finishPrompt(promptID)
        try await waitUntil("the turn ends") { harness.agentEvents.last == .turnFinished(message: "It is done.") }
        harness.clearEvents()
        harness.session.backgroundTasksEnded([TaskEnd(id: "w1", date: ended, wasStopped: false)])
        #expect(harness.agentEvents.first == .activity)
        try await waitUntil("the wait is over") { harness.agentEvents.last == .turnFinished(message: "It is done.") }
        await harness.session.shutDown()
    }

    @Test func anAgentThatDiesWithWorkLeftHasNoResult() async throws {
        let (harness, agent) = try await chatWithWorkLeft(Self.workflow)
        let held = activity(after: harness.agentEvents)
        harness.clearEvents()
        agent.close()
        try await waitUntil("the agent is gone") { !harness.agentEvents.isEmpty }
        guard case .processExited = harness.agentEvents.first else {
            Issue.record("the exit has to come first, not \(harness.agentEvents)")
            return
        }
        #expect(StatusPulse.kind(from: held, to: activity(after: [harness.agentEvents[0]], from: held), siblings: []) != .finished)
    }

    @Test func nothingRunsInTheBackgroundOnceTheAgentIsGone() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        _ = try await harness.send("Go")
        try agent.update("s-new", #"{"sessionUpdate":"tool_call","toolCallId":"sh","title":"sleep 20","kind":"execute","status":"completed","_meta":{"claudeCode":{"toolName":"Bash","toolResponse":{"backgroundTaskId":"b1"}}}}"#)
        try await waitUntil("the shell shows") { harness.session.transcript.backgroundWork.count == 1 }
        agent.close()
        try await waitUntil("the shell is taken as over") { harness.session.transcript.backgroundWork.isEmpty }
    }

    @Test func aPromptSentWhileATurnRunsWaitsForItsEnd() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let promptID = try await harness.send("First")
        harness.session.draft = "Second"
        #expect(!harness.session.canSend)
        #expect(harness.session.canQueue)
        #expect(harness.session.send())
        #expect(harness.session.draft.isEmpty)
        #expect(harness.session.queuedPrompts.map(\.text) == ["Second"])
        // The app's own prompts are not queued: its callers decide what to do with a refusal.
        #expect(!harness.session.send(text: "From the app"))
        let agent = try harness.agent()
        #expect(agent.requests(ACPMethod.sessionPrompt).count == 1)
        #expect(harness.session.transcript.readableItems == ["user: First"])

        try agent.finishPrompt(promptID)
        try await waitUntil("the queued prompt goes out") { agent.requests(ACPMethod.sessionPrompt).count == 2 }
        #expect(harness.session.queuedPrompts.isEmpty)
        #expect(harness.session.isTurnRunning)
        #expect(harness.session.transcript.readableItems == ["user: First", "user: Second"])
        await harness.session.shutDown()
    }

    @Test func stopHoldsBackTheQueueEvenWhenTheTurnEndedOnItsOwn() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let promptID = try await harness.send("First")
        harness.session.draft = "Second"
        #expect(harness.session.send())
        await harness.session.cancel()
        let agent = try harness.agent()
        try agent.finishPrompt(promptID)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.session.draft == "Second")
        #expect(harness.session.queuedPrompts.isEmpty)
        #expect(agent.requests(ACPMethod.sessionPrompt).count == 1)
        await harness.session.shutDown()
    }

    @Test func queuedPromptsGoOutOneTurnAtATime() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let first = try await harness.send("First")
        for text in ["Second", "Third"] {
            harness.session.draft = text
            #expect(harness.session.send())
        }
        let agent = try harness.agent()
        try agent.finishPrompt(first)
        try await waitUntil("the second prompt goes out") { agent.requests(ACPMethod.sessionPrompt).count == 2 }
        #expect(harness.session.queuedPrompts.map(\.text) == ["Third"])
        try agent.finishPrompt(try #require(agent.requests(ACPMethod.sessionPrompt).last?.id))
        try await waitUntil("the third prompt goes out") { agent.requests(ACPMethod.sessionPrompt).count == 3 }
        #expect(harness.session.queuedPrompts.isEmpty)
        await harness.session.shutDown()
    }

    @Test func theOwnerHearsOfTheEndOnlyOnceTheQueueIsEmpty() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let first = try await harness.send("First")
        harness.session.draft = "Second"
        #expect(harness.session.send())
        func finishedCount() -> Int {
            harness.events.count { if case .agent(.turnFinished) = $0 { true } else { false } }
        }
        let agent = try harness.agent()
        try agent.finishPrompt(first)
        try await waitUntil("the queued prompt goes out") { agent.requests(ACPMethod.sessionPrompt).count == 2 }
        #expect(finishedCount() == 0)
        try agent.finishPrompt(try #require(agent.requests(ACPMethod.sessionPrompt).last?.id))
        try await waitUntil("the last turn ends") { !harness.session.isTurnRunning }
        #expect(finishedCount() == 1)
        await harness.session.shutDown()
    }

    @Test func aQueueEmptiedAsTheTurnEndsStillReportsTheEnd() async throws {
        let harness = ChatHarness()
        try await harness.start()
        try await harness.send("First")
        harness.session.draft = "Second"
        #expect(harness.session.send())
        // The row's X is clicked between the turn's end and the queued prompt going out.
        harness.session.endTurnState(continuesWithQueue: true)
        harness.session.queuedPrompts = []
        try await waitUntil("the end is reported") {
            harness.events.contains { if case .agent(.turnFinished) = $0 { true } else { false } }
        }
        await harness.session.shutDown()
    }

    @Test func aStoppedTurnGivesTheQueueBackToTheComposer() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let promptID = try await harness.send("First")
        for text in ["Second", "Third"] {
            harness.session.draft = text
            #expect(harness.session.send())
        }
        harness.session.draft = "Being typed"
        await harness.session.cancel()
        let agent = try harness.agent()
        try agent.finishPrompt(promptID, stopReason: "cancelled")
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.session.queuedPrompts.isEmpty)
        #expect(harness.session.draft == "Second\n\nThird\n\nBeing typed")
        #expect(agent.requests(ACPMethod.sessionPrompt).count == 1)
        await harness.session.shutDown()
    }

    @Test func aQueuedPromptCanBeRemovedOrTakenBackForEditing() async throws {
        let harness = ChatHarness()
        try await harness.start()
        try await harness.send("First")
        for text in ["Second", "Third"] {
            harness.session.draft = text
            #expect(harness.session.send())
        }
        let second = try #require(harness.session.queuedPrompts.first)
        #expect(harness.session.removeQueuedPrompt(second.id)?.text == "Second")
        harness.session.editLastQueuedPrompt()
        #expect(harness.session.draft == "Third")
        #expect(harness.session.queuedPrompts.isEmpty)
        // Never over what is being typed.
        #expect(harness.session.send())
        harness.session.draft = "Typing"
        harness.session.editLastQueuedPrompt()
        #expect(harness.session.draft == "Typing")
        #expect(harness.session.queuedPrompts.map(\.text) == ["Third"])
        await harness.session.shutDown()
    }

    @Test func emptyDraftCannotBeSent() async throws {
        let harness = ChatHarness()
        try await harness.start()
        harness.session.draft = "  \n "
        #expect(!harness.session.canSend)
        await harness.session.shutDown()
    }

    @Test func attachmentsGoAsLinksOrImages() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("chatui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("main.swift")
        let image = directory.appendingPathComponent("shot.png")
        try Data("print(1)".utf8).write(to: source)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: image)

        for acceptsImages in [false, true] {
            var script = ScriptedAgent.Script()
            script.initialize = .result(ScriptedAgent.initializeResult(image: acceptsImages))
            let harness = ChatHarness(script: script)
            try await harness.start()
            let agent = try harness.agent()
            harness.session.draft = "Look"
            harness.session.addAttachments([source, image, source])
            #expect(harness.session.attachments == [source, image])
            #expect(harness.session.send())
            #expect(harness.session.attachments.isEmpty)
            try await waitUntil("the prompt arrives") { !agent.requests(ACPMethod.sessionPrompt).isEmpty }
            let prompt = try #require(agent.requests(ACPMethod.sessionPrompt).first?.params["prompt"]?.arrayValue)
            #expect(prompt.count == 3)
            #expect(prompt[0] == ["type": "text", "text": "Look"])
            #expect(prompt[1]["type"] == "resource_link")
            #expect(prompt[1]["uri"] == .string(source.absoluteString))
            #expect(prompt[1]["uri"]?.stringValue?.hasPrefix("file://") == true)
            #expect(prompt[1]["name"] == "main.swift")
            if acceptsImages {
                #expect(prompt[2]["type"] == "image")
                #expect(prompt[2]["mimeType"] == "image/png")
                #expect(prompt[2]["data"] == .string(Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString()))
            } else {
                #expect(prompt[2]["type"] == "resource_link")
                #expect(prompt[2]["name"] == "shot.png")
            }
            await harness.session.shutDown()
        }
    }

    @Test func smallTextFilesGoInlineWhenTheAgentTakesThem() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("chatui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("main.swift")
        let bare = directory.appendingPathComponent("NOTES")
        let large = directory.appendingPathComponent("large.txt")
        let binary = directory.appendingPathComponent("blob.qqq")
        let image = directory.appendingPathComponent("shot.png")
        try Data("print(1)".utf8).write(to: source)
        try Data("plain notes".utf8).write(to: bare)
        try Data(repeating: UInt8(ascii: "a"), count: ChatSession.maximumEmbeddedFileBytes + 1).write(to: large)
        try Data([0xFF, 0xFE, 0x00, 0x80]).write(to: binary)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: image)
        let files = [source, bare, large, binary, image, directory]

        for embeddedContext in [false, true] {
            var script = ScriptedAgent.Script()
            script.initialize = .result(ScriptedAgent.initializeResult(embeddedContext: embeddedContext))
            let harness = ChatHarness(script: script)
            try await harness.start()
            let agent = try harness.agent()
            harness.session.draft = "Look"
            harness.session.addAttachments(files)
            #expect(harness.session.send())
            try await waitUntil("the prompt arrives") { !agent.requests(ACPMethod.sessionPrompt).isEmpty }
            let prompt = try #require(agent.requests(ACPMethod.sessionPrompt).first?.params["prompt"]?.arrayValue)
            #expect(prompt.count == 7)
            if embeddedContext {
                #expect(prompt[1] == ["type": "resource", "resource": ["uri": .string(source.absoluteString), "text": "print(1)"]])
                #expect(prompt[2] == ["type": "resource", "resource": ["uri": .string(bare.absoluteString), "text": "plain notes"]])
            } else {
                #expect(prompt[1]["type"] == "resource_link")
                #expect(prompt[2]["type"] == "resource_link")
            }
            // Too large, not UTF-8, an image the agent does not take, a folder.
            for index in 3...6 {
                #expect(prompt[index]["type"] == "resource_link", "\(index)")
            }
            // The bubble names the files either way.
            let bubble = try #require(harness.session.transcript.items.first?.message)
            #expect(bubble.attachments.allSatisfy { if case .resourceLink = $0 { true } else { false } })
            #expect(bubble.attachments.count == 6)
            await harness.session.shutDown()
        }
    }

    @Test func inlineTextStopsAtThePromptTotal() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("chatui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Four of these fill all but 32 KB of the total, so the fifth no longer fits.
        let size = (ChatSession.maximumEmbeddedPromptBytes - (32 << 10)) / 4
        let large = (0..<5).map { directory.appendingPathComponent("part\($0).txt") }
        for file in large { try Data(repeating: UInt8(ascii: "a"), count: size).write(to: file) }
        let small = directory.appendingPathComponent("small.txt")
        try Data("fits".utf8).write(to: small)

        let blocks = ChatSession.promptBlocks(text: "", attachments: large + [small], acceptsImages: false, embedsText: true)
        let kinds = blocks.map { block -> String in
            switch block {
            case .resource: "inline"
            case .resourceLink: "link"
            default: "other"
            }
        }
        #expect(kinds == ["inline", "inline", "inline", "inline", "link", "inline"])
    }

    @Test func onlyImagesEveryModelTakesGoInline() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("chatui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let names = ["icon.svg", "photo.heic", "scan.tiff", "favicon.ico", "shot.png", "photo.jpg", "clip.gif", "hero.webp"]
        let files = names.map { directory.appendingPathComponent($0) }
        for file in files { try Data([1, 2, 3]).write(to: file) }

        // An SVG or HEIC goes as a link even to an agent that takes images: the model refuses
        // a prompt with a media type it does not know.
        let blocks = ChatSession.promptBlocks(text: "", attachments: files, acceptsImages: true)
        let kinds = blocks.map { block -> String in
            switch block {
            case let .image(_, mimeType, _): mimeType
            case let .resourceLink(link): "link:\(link.name)"
            default: "other"
            }
        }
        #expect(kinds == [
            "link:icon.svg", "link:photo.heic", "link:scan.tiff", "link:favicon.ico",
            "image/png", "image/jpeg", "image/gif", "image/webp",
        ])
    }

    @Test func burstsAreFoldedWithoutLossOrReordering() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        let promptID = try await harness.send("Count")
        var expected = ""
        for number in 0..<1000 {
            try agent.agentText("s-new", "\(number),")
            expected += "\(number),"
        }
        try agent.finishPrompt(promptID)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.session.transcript.readableItems == ["user: Count", "agent: \(expected)"])
        #expect(harness.agentEvents.last == .turnFinished(message: expected))
        // Throttled, so far fewer than one per chunk.
        #expect(harness.events.filter { $0 == .agent(.activity) }.count < 100)
        await harness.session.shutDown()
    }

    // MARK: Agent notices

    private static let notice = #"{"sessionUpdate":"notice","severity":"warning","title":"Rate limit soon","description":"80% used"}"#

    @Test func aNoticeIsShownOnceAndNeverFromHistory() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(loadSession: true))
        script.replay = [Self.notice, #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Earlier"}}"#]
        let harness = ChatHarness(script: script, existingSessionID: "s-old")
        try await harness.start()
        #expect(harness.session.transcript.readableItems == ["agent: Earlier"])
        #expect(harness.session.agentNotices.isEmpty)
        #expect(!harness.events.contains { if case .agentNotice = $0 { true } else { false } })

        try harness.agent().update("s-old", Self.notice)
        try await waitUntil("the notice shows") { !harness.session.agentNotices.isEmpty }
        let shown = try #require(harness.session.agentNotices.first)
        #expect(harness.session.agentNotices.count == 1)
        #expect(shown.severity == .warning)
        #expect(shown.title == "Rate limit soon")
        #expect(shown.description == "80% used")
        #expect(harness.events.filter { $0 == .agentNotice(shown) }.count == 1)
        // The chat's own passing problem is a different thing.
        #expect(harness.session.notice == nil)

        harness.session.dismissAgentNotice(shown.id)
        #expect(harness.session.agentNotices.isEmpty)
        await harness.session.shutDown()
    }

    @Test func onlyTheNewestNoticesAreKept() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        for number in 1...7 {
            try agent.update("s-new", #"{"sessionUpdate":"notice","severity":"info","title":"Notice \#(number)"}"#)
        }
        try await waitUntil("the last notice shows") { harness.session.agentNotices.last?.title == "Notice 7" }
        #expect(harness.session.agentNotices.map(\.title) == (3...7).map { "Notice \($0)" })
        await harness.session.shutDown()
    }

    // MARK: Continuing a stopped turn

    @Test func aTurnStoppedAtALimitCanBeContinued() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        #expect(!harness.session.continueTurn())

        let first = try await harness.send("Write it all")
        try agent.agentText("s-new", "Half of i")
        try agent.finishPrompt(first, stopReason: "max_tokens")
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.session.transcript.readableItems == ["user: Write it all", "agent: Half of i", "stopped: max_tokens"])
        #expect(harness.session.lastAgentText == "Half of i")

        #expect(harness.session.continueTurn())
        try await waitUntil("the follow-up arrives") { agent.requests(ACPMethod.sessionPrompt).count == 2 }
        let second = try #require(agent.requests(ACPMethod.sessionPrompt).last)
        #expect(second.params["prompt"] == [["type": "text", "text": "Continue"]])
        #expect(!harness.session.continueTurn())
        try agent.agentText("s-new", "t all.")
        try agent.finishPrompt(second.id)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(!harness.session.continueTurn())
        #expect(harness.session.transcript.readableItems.suffix(2) == ["user: Continue", "agent: t all."])
        await harness.session.shutDown()
    }

    @Test func aRefusalGetsAStopLineButNoContinue() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        let prompt = try await harness.send("Do the thing")
        try agent.finishPrompt(prompt, stopReason: "refusal")
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.session.transcript.readableItems.last == "stopped: refusal")
        #expect(!harness.session.continueTurn())
        await harness.session.shutDown()
    }

    // MARK: Session id

    @Test func sessionIDIsConfirmedByTheFirstUpdateOfATurn() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        // Arrives without a prompt pending: proves nothing about the conversation.
        try agent.update("s-new", #"{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"compact","description":"Compact"}]}"#)
        try await waitUntil("commands arrive") { !harness.session.transcript.availableCommands.isEmpty }
        #expect(!harness.session.isAgentSessionIDConfirmed)
        #expect(!harness.events.contains(.agentSessionIDConfirmed("s-new")))

        let promptID = try await harness.send("Hi")
        #expect(!harness.session.isAgentSessionIDConfirmed)
        try agent.agentText("s-new", "Hello")
        try await waitUntil("the id is confirmed") { harness.session.isAgentSessionIDConfirmed }
        try agent.finishPrompt(promptID)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.events.filter { $0 == .agentSessionIDConfirmed("s-new") }.count == 1)
        await harness.session.shutDown()
    }

    @Test func sessionIDIsConfirmedByAResultWithoutUpdates() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let promptID = try await harness.send("/compact")
        try harness.agent().finishPrompt(promptID)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.session.isAgentSessionIDConfirmed)
        #expect(harness.events.contains(.agentSessionIDConfirmed("s-new")))
        await harness.session.shutDown()
    }

    // MARK: Permissions

    @Test func permissionRequestsQueueAndCanBeAnsweredOutOfOrder() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        try await harness.send("Edit both")
        try agent.update("s-new", Self.editCall)
        // Codex style: next to nothing in the request; the diff comes from the transcript.
        try agent.requestPermission(id: .int(0), sessionId: "s-new", toolCall: ["toolCallId": "edit-1"])
        // Never announced: the request creates the row.
        try agent.requestPermission(id: .string("p-2"), sessionId: "s-new", toolCall: ["toolCallId": "run-1", "title": "Run make", "kind": "execute"])
        try await waitUntil("both requests show") { harness.session.permissionRequests.count == 2 }

        let first = harness.session.permissionRequests[0]
        let second = harness.session.permissionRequests[1]
        #expect(first.id == .int(0))
        #expect(first.toolCall.title == "Edit a.swift")
        #expect(first.toolCall.content == [.diff(path: "/repo/a.swift", oldText: "let a = 1", newText: "let a = 2")])
        #expect(first.options.map(\.kind) == [.allowOnce, .allowAlways, .rejectOnce])
        #expect(second.toolCall.title == "Run make")
        #expect(harness.session.transcript.toolCall(id: "run-1")?.kind == .execute)

        harness.clearEvents()
        await harness.session.respond(to: second, optionId: "reject")
        #expect(harness.session.permissionRequests.map(\.id) == [.int(0)])
        // Agents need not report a refused call, so the transcript does; otherwise the status
        // line keeps naming it as running.
        #expect(harness.session.transcript.toolCall(id: "run-1")?.status == .cancelled)
        #expect(harness.session.transcript.toolCall(id: "edit-1")?.status == .pending)
        // The chat still waits on the first, so the owner is asked to look again, not told it works.
        #expect(harness.events == [.agent(.attentionRequested(.permission, message: "Edit a.swift", request: "0"))])
        await harness.session.respond(to: first, optionId: "allow")
        #expect(harness.session.permissionRequests.isEmpty)
        #expect(harness.events.last == .agent(.activity))
        // An allowed call is the agent's to report on.
        #expect(harness.session.transcript.toolCall(id: "edit-1")?.status == .pending)
        try await waitUntil("both answers arrive") { agent.responses.count == 2 }
        #expect(agent.responses.map(\.id) == [.string("p-2"), .int(0)])
        #expect(agent.responses[0].result == .success(["outcome": ["outcome": "selected", "optionId": "reject"]]))
        #expect(agent.responses[1].result == .success(["outcome": ["outcome": "selected", "optionId": "allow"]]))
        await harness.session.shutDown()
    }

    @Test func permissionCardFollowsLaterToolUpdates() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        try await harness.send("Edit")
        try agent.requestPermission(id: .int(0), sessionId: "s-new", toolCall: ["toolCallId": "edit-1"])
        try await waitUntil("the request shows") { harness.session.permissionRequests.count == 1 }
        try agent.update("s-new", Self.editCall)
        try await waitUntil("the card has the title") { harness.session.permissionRequests.first?.toolCall.title == "Edit a.swift" }
        await harness.session.shutDown()
    }

    @Test func withdrawnRequestLeavesTheQueue() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        try await harness.send("Edit")
        try agent.requestPermission(id: .int(3), sessionId: "s-new", toolCall: ["toolCallId": "edit-1", "title": "Edit"])
        try await waitUntil("the request shows") { harness.session.permissionRequests.count == 1 }
        try agent.withdraw(.int(3))
        try await waitUntil("the request is gone") { harness.session.permissionRequests.isEmpty }
        await harness.session.shutDown()
    }

    @Test func aPermissionRequestForAnotherSessionIsAnsweredCancelled() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        try await harness.send("Edit")
        try agent.requestPermission(id: .int(7), sessionId: "s-other", toolCall: ["toolCallId": "edit-1", "title": "Edit"])
        try await waitUntil("the agent hears back") { agent.responses.count == 1 }
        #expect(agent.responses.first?.id == .int(7))
        #expect(agent.responses.first?.result == .success(["outcome": ["outcome": "cancelled"]]))
        #expect(harness.session.permissionRequests.isEmpty)
        #expect(!harness.agentEvents.contains { if case .attentionRequested = $0 { true } else { false } })
        await harness.session.shutDown()
    }

    @Test func initializeAdvertisesTheConfiguredFeatures() async throws {
        let plain = ChatHarness()
        try await plain.start()
        let plainCapabilities = try #require(plain.agent().requests(ACPMethod.initialize).first?.params["clientCapabilities"])
        #expect(plainCapabilities["session"] == nil)
        await plain.session.shutDown()

        let chat = ChatHarness(features: .chat)
        try await chat.start()
        let capabilities = try #require(chat.agent().requests(ACPMethod.initialize).first?.params["clientCapabilities"])
        #expect(capabilities["session"] == ["compaction": [:], "notices": [:], "configOptions": ["boolean": [:]], "promptSuggestions": [:]])
        #expect(capabilities["plan"] == [:])
        #expect(capabilities["elicitation"] == ["form": [:], "url": [:]])
        await chat.session.shutDown()
    }

    @Test func cancelDuringAPermissionRequest() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        let promptID = try await harness.send("Edit")
        try agent.update("s-new", Self.editCall)
        try agent.requestPermission(id: .int(0), sessionId: "s-new", toolCall: ["toolCallId": "edit-1"])
        try await waitUntil("the request shows") { harness.session.permissionRequests.count == 1 }

        await harness.session.cancel()
        #expect(harness.session.isCancelling)
        #expect(harness.session.isTurnRunning)
        #expect(harness.session.permissionRequests.isEmpty)
        try await waitUntil("cancel and the answer arrive") {
            agent.notifications(ACPMethod.sessionCancel).count == 1 && agent.responses.count == 1
        }
        #expect(agent.notifications(ACPMethod.sessionCancel).first == ["sessionId": "s-new"])
        #expect(agent.responses.first?.result == .success(["outcome": ["outcome": "cancelled"]]))

        // Updates after the cancel still count.
        try agent.agentText("s-new", "Stopped.")
        try agent.finishPrompt(promptID, stopReason: "cancelled")
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(!harness.session.isCancelling)
        #expect(harness.session.transcript.lastAgentText == "Stopped.")
        #expect(harness.session.transcript.toolCall(id: "edit-1")?.status == .cancelled)
        #expect(harness.session.transcript.lastStopReason == .cancelled)
        await harness.session.shutDown()
    }

    @Test func codexStyleRejectEndsTheTurnWithoutAToolUpdate() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        let promptID = try await harness.send("Edit")
        try agent.update("s-new", #"{"sessionUpdate":"tool_call","toolCallId":"edit-1","title":"Edit a.swift","kind":"edit","status":"in_progress"}"#)
        try agent.requestPermission(id: .int(0), sessionId: "s-new", toolCall: ["toolCallId": "edit-1"])
        try await waitUntil("the request shows") { harness.session.permissionRequests.count == 1 }
        let request = try #require(harness.session.permissionRequests.first)
        await harness.session.respond(to: request, optionId: "reject")
        try await waitUntil("the answer arrives") { agent.responses.count == 1 }
        try agent.finishPrompt(promptID, stopReason: "cancelled")
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.session.transcript.toolCall(id: "edit-1")?.status == .cancelled)
        #expect(harness.session.transcript.lastStopReason == .cancelled)
        #expect(harness.agentEvents.last == .turnInterrupted)
        await harness.session.shutDown()
    }

    // MARK: Failures during a turn

    @Test func failedPromptShowsAnInlineErrorUntilTheNextSend() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        let promptID = try await harness.send("Hi")
        try agent.update("s-new", #"{"sessionUpdate":"tool_call","toolCallId":"t1","title":"Read","kind":"read","status":"in_progress"}"#)
        try agent.failPrompt(promptID, code: JSONRPCError.internalError, message: "Model overloaded")
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.session.turnError == "The response couldn't be completed: Model overloaded")
        #expect(harness.session.phase == .ready)
        #expect(harness.session.transcript.toolCall(id: "t1")?.status == .cancelled)
        #expect(harness.agentEvents.last == .turnFailed(message: "The response couldn't be completed: Model overloaded"))
        try await harness.send("Again")
        #expect(harness.session.turnError == nil)
        await harness.session.shutDown()
    }

    @Test func processExitMidTurnEndsTheChat() async throws {
        let harness = ChatHarness(stderr: "panic: out of memory\n")
        try await harness.start()
        let agent = try harness.agent()
        try await harness.send("Run it")
        try agent.update("s-new", #"{"sessionUpdate":"tool_call","toolCallId":"run","title":"make","kind":"execute","status":"in_progress"}"#)
        try agent.requestPermission(id: .int(0), sessionId: "s-new", toolCall: ["toolCallId": "run"])
        try await waitUntil("the request shows") { harness.session.permissionRequests.count == 1 }
        agent.close()
        try await waitUntil("the chat ends") { harness.session.phase.ending != nil }

        let ending = try #require(harness.session.phase.ending)
        #expect(!ending.isClean)
        #expect(ending.message == "The connection to Fake Agent was lost.")
        #expect(ending.details == "panic: out of memory")
        #expect(!harness.session.isTurnRunning)
        #expect(harness.session.permissionRequests.isEmpty)
        #expect(harness.session.transcript.toolCall(id: "run")?.status == .cancelled)
        #expect(harness.session.transcript.readableItems.first == "user: Run it")
        #expect(harness.agentEvents.last == .processExited(code: 1))
        #expect(!harness.session.canSend)
    }

    @Test func endingMessagesDescribeTheExit() {
        let harness = ChatHarness()
        #expect(harness.session.makeEnding(.exited(code: 0)).isClean)
        #expect(harness.session.makeEnding(.exited(code: 0)).message == "Fake Agent has quit.")
        #expect(harness.session.makeEnding(.exited(code: 3)).message == "Fake Agent quit unexpectedly (exit code 3).")
        #expect(harness.session.makeEnding(.exited(code: 3)).exitCode == 3)
        #expect(ChatSession.exitCode(reportedFor: .signaled(9)) == 137)
        #expect(ChatSession.exitCode(reportedFor: .exited(code: 2)) == 2)
    }

    // MARK: Sign-in

    private static let authMethods: [JSONValue] = [
        ["id": "chat-gpt", "name": "ChatGPT"],
        ["id": "api-key", "name": "API key", "type": "agent"],
        ["id": "login", "name": "Log in", "type": "terminal", "args": ["--login"]],
    ]

    @Test func signInAtSessionCreationThenRetry() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(authMethods: Self.authMethods))
        script.newSession = [.error(JSONRPCError.authenticationRequired, "Authentication required"), .result(["sessionId": "s-new"])]
        let harness = ChatHarness(script: script)
        await harness.session.start()

        let failure = try #require(harness.session.phase.failure)
        guard case let .signInRequired(agentMethods, terminalMethods) = failure.reason else {
            Issue.record("expected sign-in, got \(failure.reason)")
            return
        }
        #expect(agentMethods.map(\.id) == ["chat-gpt", "api-key"])
        #expect(terminalMethods.map(\.id) == ["login"])
        #expect(terminalMethods.first?.args == ["--login"])
        #expect(failure.title == "Sign In to Fake Agent")
        #expect(harness.events == [.failed(failure)])

        await harness.session.authenticate(methodId: "chat-gpt")
        #expect(harness.session.phase == .ready)
        let agent = try harness.agent()
        #expect(agent.requests(ACPMethod.authenticate).first?.params == ["methodId": "chat-gpt"])
        #expect(agent.requests(ACPMethod.sessionNew).count == 2)
        #expect(harness.session.agentSessionID == "s-new")
        #expect(harness.events.last == .agent(.sessionStarted))
        await harness.session.shutDown()
    }

    @Test func signInAtFirstPromptResendsItWithoutASecondBubble() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(authMethods: Self.authMethods))
        let harness = ChatHarness(script: script)
        try await harness.start()
        let agent = try harness.agent()
        let promptID = try await harness.send("Explain this repo")
        try agent.failPrompt(promptID, code: JSONRPCError.authenticationRequired, message: "Authentication required")
        try await waitUntil("sign-in is asked for") { harness.session.phase.failure != nil }
        #expect(!harness.session.isTurnRunning)
        #expect(!harness.session.isAgentSessionIDConfirmed)
        #expect(harness.session.transcript.readableItems == ["user: Explain this repo"])
        #expect(harness.session.turnError == nil)

        await harness.session.authenticate(methodId: "api-key")
        #expect(harness.session.phase == .ready)
        #expect(harness.session.isTurnRunning)
        try await waitUntil("the prompt is resent") { agent.requests(ACPMethod.sessionPrompt).count == 2 }
        let prompts = agent.requests(ACPMethod.sessionPrompt)
        #expect(prompts[0].params == prompts[1].params)
        #expect(harness.session.transcript.readableItems == ["user: Explain this repo"])
        try agent.finishPrompt(prompts[1].id)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        await harness.session.shutDown()
    }

    @Test func retryAfterATerminalSignInResendsTheRefusedPrompt() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(authMethods: Self.authMethods))
        let harness = ChatHarness(script: script)
        try await harness.start()
        let first = try harness.agent()
        let promptID = try await harness.send("Explain this repo")
        try first.failPrompt(promptID, code: JSONRPCError.authenticationRequired, message: "Authentication required")
        try await waitUntil("sign-in is asked for") { harness.session.phase.failure != nil }

        // The app ran the terminal method; the agent has to be started again to see the login.
        await harness.session.retry()
        #expect(harness.launchCount == 2)
        let second = try harness.agent()
        try await waitUntil("the prompt is resent") { second.requests(ACPMethod.sessionPrompt).count == 1 }
        #expect(second.requests(ACPMethod.sessionPrompt).first?.params["prompt"] == first.requests(ACPMethod.sessionPrompt).first?.params["prompt"])
        #expect(harness.session.transcript.readableItems == ["user: Explain this repo"])
        #expect(harness.session.isTurnRunning)
        await harness.session.shutDown()
    }

    /// Whether the agent keeps a prompt it refused is up to the agent. It shows once either way, also
    /// when the same words were sent before.
    @Test(arguments: [false, true])
    func aResentPromptShowsOnceAfterTheConversationIsLoadedAgain(isKept: Bool) async throws {
        func user(_ text: String) -> String { #"{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"\#(text)"}}"# }
        let reply = #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Done."}}"#
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(loadSession: true, authMethods: Self.authMethods))
        script.replay = [user("Continue"), reply]
        let harness = ChatHarness(script: script, existingSessionID: "s-old")
        try await harness.start()
        let first = try harness.agent()
        let promptID = try await harness.send("Continue")
        try first.failPrompt(promptID, code: JSONRPCError.authenticationRequired, message: "Authentication required")
        try await waitUntil("sign-in is asked for") { harness.session.phase.failure != nil }

        if isKept { harness.editTemplate { $0.replay.append(user("Continue")) } }
        await harness.session.retry()
        let second = try harness.agent()
        try await waitUntil("the prompt is resent") { second.requests(ACPMethod.sessionPrompt).count == 1 }
        #expect(harness.session.transcript.readableItems == ["user: Continue", "agent: Done.", "user: Continue"])
        await harness.session.shutDown()
    }

    @Test func failedSignInKeepsAskingAndSaysWhy() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(authMethods: Self.authMethods))
        script.newSession = [.error(JSONRPCError.authenticationRequired, "Authentication required")]
        script.authenticate = .error(JSONRPCError.internalError, "Browser login was closed")
        let harness = ChatHarness(script: script)
        await harness.session.start()
        await harness.session.authenticate(methodId: "chat-gpt")
        #expect(harness.session.phase.failure?.title == "Sign In to Fake Agent")
        #expect(harness.session.notice == "Signing in to Fake Agent didn't finish. Browser login was closed")
        await harness.session.shutDown()
    }

    // MARK: Restoring

    private static let history = [
        #"{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Fix it"}}"#,
        #"{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Looking"}}"#,
        #"{"sessionUpdate":"tool_call","toolCallId":"edit-1","title":"Edit a.swift","kind":"edit","status":"completed"}"#,
        #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Done."}}"#,
    ]

    @Test func replayIsSilentAndMatchesTheLiveTranscript() async throws {
        // Live.
        let live = ChatHarness()
        try await live.start()
        let liveAgent = try live.agent()
        let promptID = try await live.send("Fix it")
        for update in Self.history.dropFirst() { try liveAgent.update("s-new", update) }
        try liveAgent.finishPrompt(promptID)
        try await waitUntil("the live turn ends") { !live.session.isTurnRunning }
        await live.session.shutDown()

        // Replayed.
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(loadSession: true, resume: true))
        script.replay = Self.history + [
            #"{"sessionUpdate":"session_info_update","title":"Fix the bug"}"#,
            #"{"sessionUpdate":"usage_update","used":100,"size":1000}"#,
        ]
        let restored = ChatHarness(script: script, existingSessionID: "s-old")
        try await restored.start()
        let agent = try restored.agent()
        #expect(agent.requests(ACPMethod.sessionLoad).first?.params == ["sessionId": "s-old", "cwd": "/repo", "mcpServers": []])
        #expect(agent.requests(ACPMethod.sessionNew).isEmpty)
        #expect(agent.requests(ACPMethod.sessionResume).isEmpty)
        #expect(restored.session.transcript.readableItems == live.session.transcript.readableItems)
        #expect(!restored.session.transcript.isReplaying)
        #expect(restored.session.agentSessionID == "s-old")
        #expect(restored.session.isAgentSessionIDConfirmed)
        #expect(!restored.session.isHistoryUnavailable)
        // Nothing that would glow or notify; the replayed title and usage go out once, after it.
        #expect(restored.events == [.agent(.sessionStarted), .titleChanged("Fix the bug"), .usageChanged(used: 100, size: 1000)])
        await restored.session.shutDown()
    }

    @Test func resumeWhenLoadIsNotOffered() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(loadSession: false, resume: true))
        let harness = ChatHarness(script: script, existingSessionID: "s-old")
        try await harness.start()
        let agent = try harness.agent()
        #expect(agent.requests(ACPMethod.sessionResume).first?.params == ["sessionId": "s-old", "cwd": "/repo", "mcpServers": []])
        #expect(agent.requests(ACPMethod.sessionNew).isEmpty)
        #expect(harness.session.agentSessionID == "s-old")
        #expect(harness.session.isAgentSessionIDConfirmed)
        #expect(harness.session.isHistoryUnavailable)
        #expect(harness.events == [.agent(.sessionStarted)])
        await harness.session.shutDown()
    }

    @Test func newSessionWhenNeitherLoadNorResumeIsOffered() async throws {
        let harness = ChatHarness(existingSessionID: "s-old")
        try await harness.start()
        let agent = try harness.agent()
        #expect(agent.requests(ACPMethod.sessionLoad).isEmpty)
        #expect(agent.requests(ACPMethod.sessionResume).isEmpty)
        #expect(agent.requests(ACPMethod.sessionNew).count == 1)
        #expect(harness.session.agentSessionID == "s-new")
        #expect(!harness.session.isAgentSessionIDConfirmed)
        #expect(harness.session.isHistoryUnavailable)
        await harness.session.shutDown()
    }

    @Test func unknownSessionOnLoadFallsBackToANewOne() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(loadSession: true, resume: true))
        script.load = .error(JSONRPCError.resourceNotFound, "Session not found")
        let harness = ChatHarness(script: script, existingSessionID: "s-gone")
        try await harness.start()
        let agent = try harness.agent()
        #expect(agent.requests(ACPMethod.sessionLoad).count == 1)
        #expect(agent.requests(ACPMethod.sessionNew).count == 1)
        #expect(harness.session.agentSessionID == "s-new")
        #expect(!harness.session.isAgentSessionIDConfirmed)
        #expect(harness.session.isHistoryUnavailable)
        #expect(harness.session.transcript.items.isEmpty)
        await harness.session.shutDown()
    }

    @Test func unknownSessionOnResumeFallsBackToANewOne() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(loadSession: false, resume: true))
        script.resume = .error(JSONRPCError.internalError, "No conversation found with session ID s-gone")
        let harness = ChatHarness(script: script, existingSessionID: "s-gone")
        try await harness.start()
        let agent = try harness.agent()
        #expect(agent.requests(ACPMethod.sessionResume).count == 1)
        #expect(agent.requests(ACPMethod.sessionNew).count == 1)
        #expect(harness.session.agentSessionID == "s-new")
        #expect(harness.session.isHistoryUnavailable)
        await harness.session.shutDown()
    }

    /// Any other error says nothing about whether the conversation is still there.
    @Test func aFailedLoadKeepsTheConversation() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(loadSession: true))
        script.load = .error(JSONRPCError.internalError, "Rate limit reached")
        let harness = ChatHarness(script: script, existingSessionID: "s-old")
        await harness.session.start()
        #expect(harness.session.phase.failure?.reason == .couldNotRestore(error: "Rate limit reached"))
        #expect(harness.session.phase.failure?.details == "Rate limit reached")
        #expect(try harness.agent().requests(ACPMethod.sessionNew).isEmpty)

        harness.editTemplate { $0.load = .result([:]) }
        await harness.session.retry()
        #expect(harness.session.phase == .ready)
        #expect(harness.session.agentSessionID == "s-old" && harness.session.isAgentSessionIDConfirmed)
        await harness.session.shutDown()
    }

    @Test func onlyAnAgentThatSaysSoLacksTheSession() {
        func isMissing(_ code: Int, _ message: String, data: JSONValue? = nil) -> Bool {
            ChatSession.isMissingSession(ACPError.rpc(JSONRPCError(code: code, message: message, data: data)))
        }
        #expect(isMissing(JSONRPCError.resourceNotFound, "Resource not found"))
        #expect(isMissing(JSONRPCError.invalidParams, "Invalid params"))
        #expect(isMissing(JSONRPCError.internalError, "Internal error", data: ["details": "No conversation found with session ID x"]))
        #expect(isMissing(JSONRPCError.internalError, "no rollout found for thread id x"))
        #expect(!isMissing(JSONRPCError.internalError, "Internal error"))
        #expect(!isMissing(JSONRPCError.internalError, "Command not found: node"))
        #expect(!isMissing(JSONRPCError.authenticationRequired, "Session not found"))
        #expect(!ChatSession.isMissingSession(ACPError.connectionClosed(.endOfStream)))
    }

    @Test func retryAfterACrashRestoresTheConversation() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(loadSession: true))
        let harness = ChatHarness(script: script)
        try await harness.start()
        let first = try harness.agent()
        let promptID = try await harness.send("Hi")
        try first.finishPrompt(promptID)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        first.close()
        try await waitUntil("the chat ends") { harness.session.phase.ending != nil }

        harness.editTemplate { $0.replay = [#"{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Hi"}}"#] }
        await harness.session.retry()
        #expect(harness.session.phase == .ready)
        #expect(harness.launchCount == 2)
        let second = try harness.agent()
        #expect(second.requests(ACPMethod.sessionLoad).first?.params["sessionId"] == "s-new")
        #expect(harness.session.transcript.readableItems == ["user: Hi"])
        await harness.session.shutDown()
    }

    // MARK: Settings

    @Test func legacyModesBecomeOneModeControl() async throws {
        var script = ScriptedAgent.Script()
        script.newSession = [.result([
            "sessionId": "s-new",
            "modes": ["currentModeId": "default", "availableModes": [["id": "default", "name": "Default"], ["id": "plan", "name": "Plan"]]],
        ])]
        let harness = ChatHarness(script: script)
        try await harness.start()
        let control = try #require(harness.session.controls.first)
        #expect(harness.session.controls.count == 1)
        #expect(control.id == ChatControl.modeFallbackID)
        #expect(control.currentChoiceName == "Default")

        await harness.session.setControl(ChatControl.modeFallbackID, to: "plan")
        #expect(try harness.agent().requests(ACPMethod.sessionSetMode).first?.params == ["sessionId": "s-new", "modeId": "plan"])
        #expect(harness.session.transcript.currentModeId == "plan")
        #expect(harness.session.controls.first?.currentChoiceName == "Plan")
        await harness.session.shutDown()
    }

    @Test func speedIsRankedWithTheModelSettings() async throws {
        func option(_ id: String, _ category: String?) -> JSONValue {
            var fields: [String: JSONValue] = ["id": .string(id), "name": .string(id), "type": "boolean", "currentValue": false]
            if let category { fields["category"] = .string(category) }
            return .object(fields)
        }
        var script = ScriptedAgent.Script()
        script.newSession = [.result(["sessionId": "s-new", "configOptions": [
            option("other", nil), option("fast", "speed"), option("effort", "thought_level"),
            option("model", "model"), option("ultra", "model_config"), option("mode", "mode"),
        ]])]
        let harness = ChatHarness(script: script)
        try await harness.start()
        #expect(harness.session.controls.map(\.id) == ["mode", "model", "fast", "effort", "ultra", "other"])
        await harness.session.shutDown()
    }

    @Test func configOptionsAreOrderedAndUpdatedFromTheAnswer() async throws {
        let options: JSONValue = [
            ["id": "fast", "name": "Fast", "type": "boolean", "currentValue": false],
            ["id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "sonnet",
             "options": [["value": "sonnet", "name": "Sonnet"], ["value": "opus", "name": "Opus"]]],
            ["id": "mode", "name": "Mode", "category": "mode", "type": "select", "currentValue": "default",
             "options": [["group": "basic", "name": "Basic", "options": [["value": "default", "name": "Default"]]]]],
        ]
        var script = ScriptedAgent.Script()
        script.newSession = [.result([
            "sessionId": "s-new", "configOptions": options,
            "modes": ["currentModeId": "default", "availableModes": [["id": "default", "name": "Default"]]],
        ])]
        var changed = options.arrayValue ?? []
        changed[1] = ["id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "opus",
                      "options": [["value": "sonnet", "name": "Sonnet"], ["value": "opus", "name": "Opus"]]]
        script.setConfigOption = .result(["configOptions": .array(changed)])
        let harness = ChatHarness(script: script)
        try await harness.start()
        #expect(harness.session.controls.map(\.id) == ["mode", "model", "fast"])
        #expect(harness.session.controls[0].value == .select(
            current: "default",
            groups: [ChatControl.ChoiceGroup(name: "Basic", choices: [ConfigOptionValue(value: "default", name: "Default")])]
        ))
        #expect(harness.session.controls[2].value == .toggle(false))

        await harness.session.setControl("model", to: "opus")
        #expect(try harness.agent().requests(ACPMethod.sessionSetConfigOption).first?.params == ["sessionId": "s-new", "configId": "model", "value": "opus"])
        #expect(harness.session.controls[1].currentChoiceName == "Opus")
        await harness.session.shutDown()
    }

    @Test func unsupportedSettingLeavesTheChatWorking() async throws {
        var script = ScriptedAgent.Script()
        script.newSession = [.result([
            "sessionId": "s-new",
            "modes": ["currentModeId": "default", "availableModes": [["id": "default", "name": "Default"], ["id": "plan", "name": "Plan"]]],
        ])]
        script.setMode = .error(JSONRPCError.methodNotFound, "Method not found")
        let harness = ChatHarness(script: script)
        try await harness.start()
        await harness.session.setControl(ChatControl.modeFallbackID, to: "plan")
        #expect(harness.session.notice == "Fake Agent can't change mode from here.")
        #expect(harness.session.transcript.currentModeId == "default")
        #expect(harness.session.phase == .ready)
        try await harness.send("Still here")
        #expect(harness.session.notice == nil)
        await harness.session.shutDown()
    }

    // MARK: Title and usage

    @Test func titleAndUsageAreReportedWhenTheyChange() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        let promptID = try await harness.send("Hi")
        try agent.update("s-new", #"{"sessionUpdate":"session_info_update","title":"Say hello"}"#)
        try agent.update("s-new", #"{"sessionUpdate":"session_info_update","_meta":{"threadStatus":"active"}}"#)
        try agent.update("s-new", #"{"sessionUpdate":"usage_update","used":10,"size":100}"#)
        try await waitUntil("usage is reported") { harness.events.contains(.usageChanged(used: 10, size: 100)) }
        // Unchanged usage is not reported again; a burst only reports where it ended up.
        try agent.update("s-new", #"{"sessionUpdate":"usage_update","used":10,"size":100}"#)
        try agent.update("s-new", #"{"sessionUpdate":"usage_update","used":15,"size":100}"#)
        try agent.update("s-new", #"{"sessionUpdate":"usage_update","used":20,"size":100}"#)
        try agent.finishPrompt(promptID)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.events.filter { if case .titleChanged = $0 { true } else { false } } == [.titleChanged("Say hello")])
        let usage = harness.events.filter { if case .usageChanged = $0 { true } else { false } }
        #expect(usage.first == .usageChanged(used: 10, size: 100))
        #expect(usage.last == .usageChanged(used: 20, size: 100))
        #expect(usage.filter { $0 == .usageChanged(used: 10, size: 100) }.count == 1)
        #expect(harness.session.transcript.title == "Say hello")
        await harness.session.shutDown()
    }

    // MARK: Stopping

    @Test func shutDownEndsQuietly() async throws {
        let harness = ChatHarness()
        try await harness.start()
        try await harness.send("Hi")
        harness.clearEvents()
        await harness.session.shutDown()
        #expect(harness.session.phase.ending?.isClean == true)
        #expect(!harness.session.isTurnRunning)
        #expect(harness.events.isEmpty)
        #expect(harness.session.transcript.readableItems == ["user: Hi"])
    }

    @Test func terminateNowStopsTheAgentAtOnce() async throws {
        let harness = ChatHarness()
        try await harness.start()
        harness.clearEvents()
        harness.session.terminateNow()
        #expect(harness.session.phase.ending != nil)
        // The fake's end of the pipe was closed, so the agent sees end of input.
        let agent = try harness.agent()
        #expect(throws: (any Error).self) { try agent.agentText("s-new", "late") }
        #expect(harness.events.isEmpty)
    }

    // MARK: Previews

    @Test func previewsShowTheirState() {
        #expect(ChatSession.preview(.empty).phase == .ready)
        #expect(ChatSession.preview(.empty).controls.map(\.id) == ["mode", "model", "effort"])
        #expect(ChatSession.preview(.streaming).isTurnRunning)
        #expect(ChatSession.preview(.awaitingPermission).permissionRequests.count == 1)
        #expect(ChatSession.preview(.installing).phase == .starting(.installing(agentName: "Claude Code", fraction: 0.42)))
        #expect(ChatSession.preview(.signInRequired).phase.failure?.title == "Sign In to Claude Code")
        #expect(ChatSession.preview(.nodeMissing).phase.failure?.reason == .nodeMissing)
        #expect(ChatSession.preview(.ended).phase.ending?.isClean == false)
        let finished = ChatSession.preview(.finished)
        #expect(finished.transcript.plan.count == 4)
        #expect(finished.transcript.items.count == 7)
        #expect(!finished.send(text: "Previews do nothing"))
    }
}
