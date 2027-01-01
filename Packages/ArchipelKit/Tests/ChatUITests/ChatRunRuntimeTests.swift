import ACPKit
import ArchipelCore
@testable import ChatUI
import Foundation
import Testing

/// A run's sessions are chats driven by an engine and typed into by a person at the same time, so
/// the runtime has to tell the two apart and hand each turn's end to whoever started it.
@MainActor
struct ChatRunRuntimeTests {
    private let harness = RuntimeHarness()
    private var runtime: ChatRunRuntime { harness.runtime }

    @Test func aSessionStartsInTheModeItsAccessCallsFor() async throws {
        harness.script.newSession = [.result(["sessionId": "s-new", "configOptions": RuntimeHarness.options])]
        let id = UUID()

        let info = try await runtime.startSession(harness.request(id, role: .reviewer, access: .readOnly))

        let agent = try harness.agent(id)
        let changes = agent.requests(ACPMethod.sessionSetConfigOption).map(\.params)
        #expect(changes == [["sessionId": "s-new", "configId": "mode", "value": "plan"]])
        #expect(info.resolvedMode == "plan")
        #expect(info.notes.isEmpty)
    }

    @Test func anEditingSessionStaysInTheModeItIsAlreadyIn() async throws {
        harness.script.newSession = [.result(["sessionId": "s-new", "configOptions": RuntimeHarness.options])]
        let id = UUID()

        let info = try await runtime.startSession(harness.request(id, role: .worker, access: .edit))

        #expect(try harness.agent(id).requests(ACPMethod.sessionSetConfigOption).isEmpty)
        #expect(info.resolvedMode == "build")
    }

    @Test func aModelIsFoundByNameAndAMissingOneIsSaid() async throws {
        harness.script.newSession = [.result(["sessionId": "s-new", "configOptions": RuntimeHarness.options])]
        let found = UUID(), missing = UUID()

        let first = try await runtime.startSession(
            harness.request(found, access: .edit, model: ModelPreference(model: "Big Model", thoughtLevel: "high")))
        let second = try await runtime.startSession(
            harness.request(missing, access: .edit, model: ModelPreference(model: "nonexistent")))

        let changes = try harness.agent(found).requests(ACPMethod.sessionSetConfigOption).map(\.params)
        #expect(changes == [
            ["sessionId": "s-new", "configId": "model", "value": "vendor/big"],
            ["sessionId": "s-new", "configId": "effort", "value": "high"],
        ])
        #expect(first.resolvedModel == "Big Model")
        #expect(first.notes.isEmpty)
        #expect(second.notes.count == 1)
        #expect(second.notes[0].contains("nonexistent"))
    }

    /// A reviewer started in whatever mode the agent happens to be in could be one that edits.
    @Test func aReadOnlyRoleDoesNotStartWithoutAConfirmedMode() async throws {
        // The default script offers no modes at all.
        let id = UUID()
        await #expect(throws: (any Error).self) {
            _ = try await runtime.startSession(harness.request(id, role: .reviewer, access: .readOnly))
        }
        #expect(!runtime.isOpen(id))
        #expect(runtime.chat(for: id)?.phase.ending != nil)
    }

    @Test func aWorkerWithoutAModeToChooseStartsWithANote() async throws {
        let info = try await runtime.startSession(harness.request(UUID(), role: .worker, access: .edit))
        #expect(info.notes.count == 1)
    }

    /// Codex's modes all fail inside the app's sandbox, so a bounded launch reads its own table.
    @Test func aBoundedLaunchPicksFromTheModesThatWorkInTheSandbox() async throws {
        harness.bounded = true
        harness.script.newSession = [.result(["sessionId": "s-new", "configOptions": RuntimeHarness.options])]
        let reviewer = UUID(), worker = UUID()

        await #expect(throws: (any Error).self) {
            _ = try await runtime.startSession(harness.request(reviewer, role: .reviewer, access: .readOnly))
        }
        let info = try await runtime.startSession(harness.request(worker, role: .worker, access: .edit))

        #expect(try harness.agent(reviewer).requests(ACPMethod.sessionSetConfigOption).isEmpty)
        #expect(try harness.agent(worker).requests(ACPMethod.sessionSetConfigOption).isEmpty)
        #expect(info.notes.count == 1)
    }

    /// Asking about everything is for the roles that change things: a planner stays read-only.
    @Test func aPlannerUnderAskEverythingIsReadOnlyAndAWorkerNeedsAnAskingMode() async throws {
        harness.script.newSession = [.result(["sessionId": "s-new", "configOptions": RuntimeHarness.options])]
        let planner = UUID()
        let info = try await runtime.startSession(harness.request(planner, role: .planner, access: .ask))
        #expect(info.resolvedMode == "plan")
        // The scripted agent, like OpenCode, has no mode that asks before each change.
        await #expect(throws: (any Error).self) {
            _ = try await runtime.startSession(harness.request(UUID(), role: .worker, access: .ask))
        }
    }

    @Test func theEnginesPromptWaitsForTheUsersRunningTurn() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let agent = try harness.agent(id)
        let chat = try #require(runtime.chat(for: id))

        chat.draft = "my own question"
        #expect(chat.send())
        try await waitUntil("the user's prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 1 }
        async let result = runtime.runTurn("the engine's prompt", displayedAs: nil, in: id)
        // Nothing of the engine's goes out while the user's turn runs.
        try await Task.sleep(for: .milliseconds(50))
        #expect(agent.requests(ACPMethod.sessionPrompt).count == 1)
        try agent.agentText("s-new", "Answer to you.")
        try agent.finishPrompt(agent.requests(ACPMethod.sessionPrompt)[0].id)

        try await waitUntil("the engine's prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 2 }
        try agent.agentText("s-new", "Handoff.", messageId: "second")
        try agent.finishPrompt(agent.requests(ACPMethod.sessionPrompt)[1].id)
        #expect(await result == TurnResult(outcome: .endTurn, text: "Handoff."))
    }

    @Test func aRunChatDoesNotAdvertiseQuestions() async throws {
        harness.features = [.elicitationForm, .elicitationURL, .promptSuggestions, .plans, .subagents]
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let agent = try harness.agent(id)
        let capabilities = try #require(agent.requests(ACPMethod.initialize).first?.params["clientCapabilities"])
        #expect(capabilities["elicitation"] == nil)
        #expect(capabilities["session"]?["promptSuggestions"] == nil)
        #expect(capabilities["subagents"] == nil)
        #expect(capabilities["plan"] == [:])

        // An agent that asks anyway is told the method is unknown, as before questions existed.
        try agent.requestForm(id: .int(1), properties: #"{"a":{"type":"string"}}"#)
        try await waitUntil("it is answered") { agent.response(to: .int(1)) != nil }
        #expect(agent.response(to: .int(1)).flatMap { if case let .failure(error) = $0 { error.code } else { nil } } == JSONRPCError.methodNotFound)
        #expect(runtime.chat(for: id)?.elicitations.isEmpty == true)
    }

    /// The planner may ask through a form. The run is told about the question and about its
    /// answer, the answer without waiting for the agent to say anything more.
    @Test func thePlannerMayAskAndTheRunHearsOfTheQuestionAndItsAnswer() async throws {
        harness.features = [.elicitationForm, .elicitationURL, .promptSuggestions, .plans, .subagents]
        harness.script.newSession = [.result(["sessionId": "s-new", "configOptions": RuntimeHarness.options])]
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id, role: .planner, access: .readOnly))
        let agent = try harness.agent(id)
        let capabilities = try #require(agent.requests(ACPMethod.initialize).first?.params["clientCapabilities"])
        #expect(capabilities["elicitation"]?["form"] != nil)
        #expect(capabilities["elicitation"]?["url"] == nil)
        #expect(capabilities["subagents"] == nil)
        let chat = try #require(runtime.chat(for: id))
        harness.record()

        async let result = runtime.runTurn("Plan it", displayedAs: nil, in: id)
        try await waitUntil("the prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 1 }
        try agent.requestForm(id: .int(1), message: "Which database?", properties: #"{"a":{"type":"string"}}"#)
        let asked = try await harness.next { if case let .questionAsked(session, message) = $0 { (session, message) } else { nil } }
        #expect(asked == (id, "Which database?"))
        let question = try #require(chat.elicitations.first)

        #expect(await chat.submit(question, values: ["a": .string("SQLite")]).isEmpty)
        _ = try await harness.next { if case .questionsSettled(id) = $0 { true } else { nil } }

        try agent.agentText("s-new", "Planned.")
        try agent.finishPrompt(agent.requests(ACPMethod.sessionPrompt)[0].id)
        #expect(await result == TurnResult(outcome: .endTurn, text: "Planned."))
    }

    /// The second guard, for a question that reaches the chat anyway: it is put away at once and
    /// the engine's turn ends as it would have.
    @Test func aQuestionThatArrivesAnywayIsDismissedAndTheRunGoesOn() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let agent = try harness.agent(id)
        let chat = try #require(runtime.chat(for: id))

        async let result = runtime.runTurn("Do the task", displayedAs: nil, in: id)
        try await waitUntil("the prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 1 }
        // The connection refuses questions it did not advertise, so this one is handed to the
        // chat directly, as if a connection had let it through.
        let inbox = try #require(chat.inbox)
        let question = CreateElicitationRequest(
            message: "Which fruit?", scope: .session(sessionId: "s-new", toolCallId: nil),
            mode: .form(ElicitationSchema(fields: [ElicitationField(name: "a", kind: .text(.init()))]))
        )
        _ = inbox.append(.elicitationRequest(id: .int(41), question))
        chat.drain(inbox)
        try await waitUntil("the question is put away") { chat.elicitations.isEmpty }
        #expect(chat.transcript.items.contains(.question(ChatQuestionRecord(id: "question-0", message: "Which fruit?", outcome: .cancelled))))

        try agent.agentText("s-new", "Went on without it.")
        try agent.finishPrompt(agent.requests(ACPMethod.sessionPrompt)[0].id)
        #expect(await result == TurnResult(outcome: .endTurn, text: "Went on without it."))
    }

    @Test func anAgentWithoutAChatCannotStart() async throws {
        harness.available = false
        await #expect(throws: (any Error).self) {
            _ = try await runtime.startSession(harness.request(UUID()))
        }
    }

    @Test func theEnginesTurnComesBackWithTheReplyWhileTheChatShowsOneLine() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let agent = try harness.agent(id)

        async let result = runtime.runTurn("pages of instructions", displayedAs: "Task T1: Add schema", in: id)
        try await waitUntil("the prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 1 }
        let prompt = try #require(agent.requests(ACPMethod.sessionPrompt).first)
        try agent.agentText("s-new", "All done.")
        try agent.finishPrompt(prompt.id)

        #expect(await result == TurnResult(outcome: .endTurn, text: "All done."))
        #expect(prompt.params["prompt"] == [["type": "text", "text": "pages of instructions"]])
        let chat = try #require(runtime.chat(for: id))
        #expect(chat.transcript.readableItems == ["user: Task T1: Add schema", "agent: All done."])
    }

    /// The run shows only this message, so it has to say what went wrong by itself.
    @Test func aConversationThatFailsToLoadStopsTheSessionWithTheAgentsError() async throws {
        harness.script.initialize = .result(ScriptedAgent.initializeResult(loadSession: true))
        harness.script.load = .error(JSONRPCError.internalError, "Rate limit reached")
        let id = UUID()
        var request = harness.request(id, role: .planner, access: .explore)
        request.resumeAgentSessionID = "s-old"

        let error = await #expect(throws: ChatRunRuntime.StartError.self) { _ = try await runtime.startSession(request) }
        #expect(error?.localizedDescription == "The conversation couldn't be restored. Rate limit reached")
        #expect(try harness.agent(id).requests(ACPMethod.sessionNew).isEmpty)
        #expect(!runtime.isOpen(id))
    }

    @Test func aNoticeDuringATurnLeavesItsResultAlone() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let agent = try harness.agent(id)

        async let result = runtime.runTurn("Do the task", displayedAs: "Task T1", in: id)
        try await waitUntil("the prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 1 }
        let prompt = try #require(agent.requests(ACPMethod.sessionPrompt).first)
        try agent.agentText("s-new", "All done.")
        try agent.update("s-new", #"{"sessionUpdate":"notice","severity":"error","title":"Usage limit reached"}"#)
        let chat = try #require(runtime.chat(for: id))
        try await waitUntil("the notice shows") { !chat.agentNotices.isEmpty }
        try agent.finishPrompt(prompt.id)

        #expect(await result == TurnResult(outcome: .endTurn, text: "All done."))
    }

    @Test func aTurnTheUserStartedIsReportedAsTheirs() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let agent = try harness.agent(id)
        let chat = try #require(runtime.chat(for: id))
        harness.record()

        chat.draft = "one more thing"
        #expect(chat.send())
        let started = try await harness.next { event in
            if case let .userTurnStarted(session) = event { return session }
            return nil
        }
        #expect(started == id)
        try await waitUntil("the prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 1 }
        try agent.agentText("s-new", "Noted.")
        try agent.finishPrompt(try #require(agent.requests(ACPMethod.sessionPrompt).first).id)

        let finished = try await harness.next { event in
            if case let .userTurnFinished(session, result) = event { return (session, result) }
            return nil
        }
        #expect(finished.0 == id)
        #expect(finished.1 == TurnResult(outcome: .endTurn, text: "Noted."))
    }

    /// The run has already judged that text and would pause for a question the user just answered.
    @Test func aTurnWithoutTextIsNotGivenAnEarlierReply() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let agent = try harness.agent(id)
        let chat = try #require(runtime.chat(for: id))
        async let first = runtime.runTurn("Do it", displayedAs: nil, in: id)
        try await waitUntil("the prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 1 }
        try agent.agentText("s-new", "Which database?")
        try agent.finishPrompt(agent.requests(ACPMethod.sessionPrompt)[0].id)
        #expect(await first == TurnResult(outcome: .endTurn, text: "Which database?"))

        harness.record()
        chat.draft = "Postgres"
        #expect(chat.send())
        try await waitUntil("the answer arrives") { agent.requests(ACPMethod.sessionPrompt).count == 2 }
        try agent.update("s-new", #"{"sessionUpdate":"tool_call","toolCallId":"t","title":"Edit","kind":"edit","status":"completed"}"#)
        try agent.finishPrompt(agent.requests(ACPMethod.sessionPrompt)[1].id)
        let result = try await harness.next { event in
            if case let .userTurnFinished(_, result) = event { return result }
            return nil
        }
        #expect(result == TurnResult(outcome: .endTurn, text: ""))
    }

    @Test func aTurnCostsWhatTheChatsTotalWentUpBy() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let agent = try harness.agent(id)
        var costs: [Double?] = []
        for (turn, total) in [0.25, 0.75].enumerated() {
            async let result = runtime.runTurn("go on", displayedAs: nil, in: id)
            try await waitUntil("prompt \(turn + 1) arrives") { agent.requests(ACPMethod.sessionPrompt).count == turn + 1 }
            try agent.update("s-new", #"{"sessionUpdate":"usage_update","used":1,"size":100,"cost":{"amount":\#(total),"currency":"USD"}}"#)
            try agent.finishPrompt(agent.requests(ACPMethod.sessionPrompt)[turn].id)
            let ended = await result
            #expect(ended.currency == "USD")
            costs.append(ended.cost)
        }
        #expect(costs == [0.25, 0.5])
    }

    @Test func aMessageTypedDuringTheEnginesTurnEndsWithIt() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let agent = try harness.agent(id)
        let chat = try #require(runtime.chat(for: id))

        async let result = runtime.runTurn("do the task", displayedAs: nil, in: id)
        try await waitUntil("the first prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 1 }
        chat.draft = "also rename it"
        #expect(chat.send())
        try agent.agentText("s-new", "First part.")
        try agent.finishPrompt(agent.requests(ACPMethod.sessionPrompt)[0].id)
        try await waitUntil("the queued prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 2 }
        try agent.agentText("s-new", "Renamed too.", messageId: "second")
        try agent.finishPrompt(agent.requests(ACPMethod.sessionPrompt)[1].id)

        // One end for the engine, after what the user typed ahead. What they typed may have
        // changed the work, so a result written before it is not the task's result. The reply the
        // engine reads is the last one, and when that lacks its result the engine asks for it.
        #expect(await result.text == "Renamed too.")
    }

    @Test func aPermissionRequestIsPassedOnAndAnswered() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let agent = try harness.agent(id)
        harness.record()

        async let result = runtime.runTurn("edit it", displayedAs: nil, in: id)
        try await waitUntil("the prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 1 }
        try agent.requestPermission(id: .int(900), sessionId: "s-new", toolCall: RuntimeHarness.editCall)

        let ask = try await harness.next { event in
            if case let .permissionAsked(ask) = event { return ask }
            return nil
        }
        #expect(ask.sessionID == id)
        #expect(ask.toolKind == .edit)
        #expect(ask.paths == ["/repo/a.swift"])
        #expect(ask.options.map(\.kind) == [.allowOnce, .allowAlways, .rejectOnce])

        await runtime.respond(to: ask.id, in: id, optionID: "allow")
        try await waitUntil("the answer arrives") { !agent.responses.isEmpty }
        #expect(runtime.chat(for: id)?.permissionRequests.isEmpty == true)

        try agent.finishPrompt(agent.requests(ACPMethod.sessionPrompt)[0].id)
        _ = await result
    }

    /// One readable place inside the worktree must not vouch for another that could not be read.
    @Test func aRequestWithAPlaceThatCannotBeReadIsOfNoKnownKind() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let agent = try harness.agent(id)
        harness.record()

        async let result = runtime.runTurn("edit it", displayedAs: nil, in: id)
        try await waitUntil("the prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 1 }
        try agent.requestPermission(id: .int(902), sessionId: "s-new", toolCall: [
            "toolCallId": "call-2", "title": "Edit two files", "kind": "edit", "status": "pending",
            "locations": [["path": "/repo/a.swift"], ["file": "/etc/hosts"]],
        ])
        let ask = try await harness.next { event in
            if case let .permissionAsked(ask) = event { return ask }
            return nil
        }
        #expect(ask.toolKind == .other)

        await runtime.respond(to: ask.id, in: id, optionID: "reject")
        try agent.finishPrompt(agent.requests(ACPMethod.sessionPrompt)[0].id)
        _ = await result
    }

    @Test func aRequestTheUserAnswersInTheChatIsTakenBack() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let agent = try harness.agent(id)
        let chat = try #require(runtime.chat(for: id))
        harness.record()

        async let result = runtime.runTurn("edit it", displayedAs: nil, in: id)
        try await waitUntil("the prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 1 }
        try agent.requestPermission(id: .int(901), sessionId: "s-new", toolCall: RuntimeHarness.editCall)
        let ask = try await harness.next { event in
            if case let .permissionAsked(ask) = event { return ask }
            return nil
        }

        await chat.respond(to: try #require(chat.permissionRequests.first), optionId: "reject")

        let withdrawn = try await harness.next { event in
            if case let .permissionWithdrawn(askID, session) = event { return (askID, session) }
            return nil
        }
        #expect(withdrawn.0 == ask.id)
        #expect(withdrawn.1 == id)

        try agent.finishPrompt(agent.requests(ACPMethod.sessionPrompt)[0].id)
        _ = await result
    }

    @Test func endingASessionMidTurnReleasesWhoeverWaits() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let agent = try harness.agent(id)

        async let result = runtime.runTurn("long task", displayedAs: nil, in: id)
        try await waitUntil("the prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 1 }
        await runtime.endSession(id)

        #expect(await result.outcome == .cancelled)
        #expect(!runtime.isOpen(id))
        // The conversation stays readable after its agent is gone.
        #expect(runtime.chat(for: id) != nil)
        #expect(await runtime.runTurn("again", displayedAs: nil, in: id).outcome == .processExited)
    }

    @Test func quittingStillSignalsTheAgentOfAnEndedSession() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        await runtime.endSession(id)
        #expect(harness.terminations.withLock { $0 } == 0)
        runtime.terminateAll()
        #expect(harness.terminations.withLock { $0 } == 1)
    }

    @Test func endingASessionClosesItOnTheAgent() async throws {
        harness.script.initialize = .result(ScriptedAgent.initializeResult(close: true))
        for _ in 0..<5 {
            let id = UUID()
            _ = try await runtime.startSession(harness.request(id))
            let agent = try harness.agent(id)

            let elapsed = await ContinuousClock().measure { await runtime.endSession(id) }
            // The close may have been given up on, as an agent on a busy Mac can be too late.
            guard elapsed < ChatSession.sessionCloseLimit else { continue }

            #expect(agent.requests(ACPMethod.sessionClose).map(\.params) == [["sessionId": "s-new"]])
            #expect(agent.requests(ACPMethod.sessionDelete).isEmpty)
            return
        }
        Issue.record("the agent never answered in time")
    }

    @Test func anAgentThatDiesEndsTheTurnAndTheSession() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let agent = try harness.agent(id)
        harness.record()

        async let result = runtime.runTurn("task", displayedAs: nil, in: id)
        try await waitUntil("the prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 1 }
        agent.close()

        #expect(await result.outcome == .processExited)
        let ended = try await harness.next { event in
            if case let .sessionEnded(session) = event { return session }
            return nil
        }
        #expect(ended == id)
    }

    /// The chat only finds out that the agent has ended while sending the prompt.
    @Test func aPromptForAnAgentThatJustDiedComesBackOnce() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let chat = try #require(runtime.chat(for: id))
        // Still in the inbox, as if the connection had just closed and the main thread was busy.
        #expect(chat.inbox?.append(.closed(.endOfStream)) == .drain)
        #expect(await runtime.runTurn("Go on", displayedAs: nil, in: id) == TurnResult(outcome: .processExited))
        #expect(!runtime.isOpen(id))
    }

    @Test func aStoppedTurnComesBackAsCancelled() async throws {
        let id = UUID()
        _ = try await runtime.startSession(harness.request(id))
        let agent = try harness.agent(id)

        async let result = runtime.runTurn("task", displayedAs: nil, in: id)
        try await waitUntil("the prompt arrives") { agent.requests(ACPMethod.sessionPrompt).count == 1 }
        await runtime.cancelTurn(in: id)
        try await waitUntil("the cancel arrives") { !agent.notifications(ACPMethod.sessionCancel).isEmpty }
        try agent.finishPrompt(agent.requests(ACPMethod.sessionPrompt)[0].id, stopReason: "cancelled")

        #expect(await result.outcome == .cancelled)
    }

    @Test func modelsAreMatchedByIdThenByName() {
        let choices = [
            ConfigOptionValue(value: "default", name: "Default (recommended)", description: "Opus 5.5"),
            ConfigOptionValue(value: "opus", name: "Opus 5.5", description: nil),
            ConfigOptionValue(value: "fable", name: "Fable 5.2", description: nil),
        ]
        #expect(ChatRunRuntime.match("opus", among: choices) == "opus")
        #expect(ChatRunRuntime.match("Fable 5.2", among: choices) == "fable")
        #expect(ChatRunRuntime.match("fable", among: choices) == "fable")
        #expect(ChatRunRuntime.match("Default", among: choices) == "default")
        #expect(ChatRunRuntime.match("sonnet", among: choices) == nil)
    }

    @Test func builtInModesComeFromTheAdapters() {
        let expected: [String: [AccessLevel: [String]]] = [
            "claude": [.explore: ["default"], .readOnly: ["default"], .edit: ["auto", "acceptEdits"], .ask: ["default"]],
            "codex": [.explore: ["read-only"], .readOnly: ["read-only"], .edit: ["agent", "workspace-write"], .ask: ["read-only"]],
            "opencode": [.explore: ["plan"], .readOnly: ["plan"], .edit: ["build"]],
        ]
        for agent in [AgentKind.claude, .codex, .opencode, .shell] {
            for access in [AccessLevel.explore, .readOnly, .edit, .ask] {
                #expect(AccessModes.builtIn.candidates(for: agent, access: access) == expected[agent.rawValue]?[access] ?? [])
            }
        }
    }

    @Test func noBuiltInModeSkipsTheAgentsOwnChecks() {
        let unchecked: Set<String> = ["bypassPermissions", "agent-full-access", "danger-full-access", "yolo"]
        for agent in [AgentKind.claude, .codex, .opencode] {
            for access in [AccessLevel.explore, .readOnly, .edit, .ask] {
                for bounded in [false, true] {
                    #expect(unchecked.isDisjoint(with: AccessModes.builtIn.candidates(for: agent, access: access, bounded: bounded)))
                }
            }
        }
    }

    /// Every Codex mode applies Codex's own sandbox, which fails inside the app's with exit 71.
    @Test func boundedRunsPickNoCodexModeAndTheOthersAsUsual() {
        for access in [AccessLevel.explore, .readOnly, .edit, .ask] {
            #expect(AccessModes.builtIn.candidates(for: .codex, access: access, bounded: true).isEmpty)
            for agent in [AgentKind.claude, .opencode] {
                #expect(AccessModes.builtIn.candidates(for: agent, access: access, bounded: true) == AccessModes.builtIn.candidates(for: agent, access: access))
            }
        }
    }
}

/// A runtime whose chats each talk to a scripted agent of their own.
@MainActor
final class RuntimeHarness {
    var script = ScriptedAgent.Script()
    var available = true
    /// Whether the chats' launches come back as the app's sandbox wraps them.
    var bounded = false
    /// What each chat is configured to advertise, before the runtime takes anything away.
    var features: ClientFeatures = []
    private var agents: [ObjectIdentifier: Locked<[ScriptedAgent]>] = [:]
    /// How often any chat's connection was told to terminate.
    let terminations = Locked(0)
    private(set) lazy var runtime = ChatRunRuntime(
        makeChat: { [unowned self] _, folder, resuming in
            guard self.available else { return nil }
            let launched = Locked<[ScriptedAgent]>([])
            let script = self.script
            let terminations = self.terminations
            let bounded = self.bounded
            var configuration = ChatSession.Configuration(
                agentName: "Fake Agent",
                workingDirectory: folder.path,
                existingAgentSessionID: resuming,
                clientInfo: Implementation(name: "archipel-tests", version: "1.0"),
                resolveLaunch: { _ in ChatLaunch(executable: URL(fileURLWithPath: "/usr/bin/true"), isBounded: bounded) },
                connect: { _, _ in
                    let (client, agentEnd) = InMemoryTransport.pair()
                    let agent = ScriptedAgent(agentEnd, script: script)
                    launched.withLock { $0.append(agent) }
                    return ChatAgentConnection(
                        transport: client,
                        stderrText: { "" },
                        terminateNow: {
                            terminations.withLock { $0 += 1 }
                            agentEnd.closeNow()
                        },
                        waitForExit: { _ in true }
                    )
                },
                timing: ChatSession.Timing(request: .seconds(40), loadSession: .seconds(40), cancelGrace: .seconds(40))
            )
            configuration.features = self.features
            let chat = ChatSession(configuration: configuration)
            self.agents[ObjectIdentifier(chat)] = launched
            return chat
        },
        // The scripted agent's modes are OpenCode's, the simplest pair: one that edits, one that reads.
        // Bounded, it fits no role, as Codex's modes do.
        modes: AccessModes(["fake": [.explore: ["plan"], .readOnly: ["plan"], .edit: ["build"]]], bounded: ["fake": [:]])
    )

    func request(
        _ id: UUID, role: RunRole = .worker, access: AccessLevel = .edit, model: ModelPreference? = nil
    ) -> AgentSessionRequest {
        AgentSessionRequest(
            sessionID: id, runID: UUID(), role: role, taskID: role == .worker ? "T1" : nil,
            agent: AgentKind(rawValue: "fake"), workingDirectory: URL(fileURLWithPath: "/repo"),
            access: access, model: model, resumeAgentSessionID: nil
        )
    }

    func agent(_ id: UUID, sourceLocation: SourceLocation = #_sourceLocation) throws -> ScriptedAgent {
        let chat = try #require(runtime.chat(for: id), sourceLocation: sourceLocation)
        let launched = try #require(agents[ObjectIdentifier(chat)], sourceLocation: sourceLocation)
        return try #require(launched.withLock { $0.last }, sourceLocation: sourceLocation)
    }

    private(set) var recorded: [RuntimeEvent] = []
    private var recorder: Task<Void, Never>?

    /// Starts collecting the runtime's events, from here on.
    func record() {
        guard recorder == nil else { return }
        let events = runtime.events
        recorder = Task { [weak self] in
            for await event in events { self?.recorded.append(event) }
        }
    }

    /// The first recorded event `pick` accepts, waiting for it. Others, such as activity, are
    /// skipped: how many there are depends on timing.
    func next<Value>(sourceLocation: SourceLocation = #_sourceLocation, _ pick: (RuntimeEvent) -> Value?) async throws -> Value {
        try await waitUntil("an expected runtime event", sourceLocation: sourceLocation) { recorded.contains { pick($0) != nil } }
        return try #require(recorded.lazy.compactMap(pick).first, sourceLocation: sourceLocation)
    }

    static let options: JSONValue = [
        [
            "id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "vendor/small",
            "options": [["value": "vendor/small", "name": "Small Model"], ["value": "vendor/big", "name": "Big Model"]],
        ],
        [
            "id": "effort", "name": "Effort", "category": "thought_level", "type": "select", "currentValue": "medium",
            "options": [["value": "low", "name": "Low"], ["value": "medium", "name": "Medium"], ["value": "high", "name": "High"]],
        ],
        [
            "id": "mode", "name": "Session Mode", "category": "mode", "type": "select", "currentValue": "build",
            "options": [["value": "build", "name": "Build"], ["value": "plan", "name": "Plan"]],
        ],
    ]

    static let editCall: JSONValue = [
        "toolCallId": "call-1", "title": "Edit a.swift", "kind": "edit", "status": "pending",
        "locations": [["path": "/repo/a.swift"]],
    ]
}
