import ACPKit
import ArchipelCore
@testable import ChatUI
import Foundation
import Observation
import Testing

/// Questions from the agent: forms and pages, how they queue with permission requests, and how
/// they end.
@MainActor
@Suite(.timeLimit(.minutes(3)))
struct ChatElicitationTests {
    private static let features: ClientFeatures = [.elicitationForm, .elicitationURL]
    /// Claude's AskUserQuestion with one question.
    private static let fruit = #"""
    {"question_0":{"type":"string","title":"Fruit","oneOf":[{"const":"Apple","title":"Apple"},{"const":"Pear","title":"Pear tree"}]},
     "question_0_custom":{"type":"string","title":"Other"}}
    """#

    private func started() async throws -> (ChatHarness, ScriptedAgent) {
        let harness = ChatHarness(features: Self.features)
        try await harness.start()
        return (harness, try harness.agent())
    }

    private func record(_ session: ChatSession) -> ChatQuestionRecord? {
        session.transcript.items.lazy.compactMap { item -> ChatQuestionRecord? in
            if case let .question(record) = item { record } else { nil }
        }.last
    }

    @Test func aQuestionAsksForAttentionAndTheAnswerGoesBack() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Pick a fruit")
        harness.clearEvents()
        try agent.requestForm(id: .int(1), message: "Which fruit?", properties: Self.fruit, toolCallId: "toolu_1")
        try await waitUntil("the question shows") { harness.session.elicitations.count == 1 }

        let question = try #require(harness.session.elicitations.first)
        #expect(question.message == "Which fruit?")
        #expect(question.sessionId == "s-new")
        #expect(question.toolCallId == "toolu_1")
        #expect(question.isAnswerable)
        guard case let .form(schema) = question.content else { Issue.record("expected a form"); return }
        #expect(schema.fields.map(\.name) == ["question_0", "question_0_custom"])
        #expect(harness.session.pendingRequest == .elicitation(question))
        #expect(harness.session.isAwaitingUser)
        #expect(harness.events.contains(.agent(.attentionRequested(.question, message: "Which fruit?", request: "1"))))
        #expect(record(harness.session) == ChatQuestionRecord(id: "question-0", message: "Which fruit?", toolCallId: "toolu_1"))

        harness.clearEvents()
        let problems = await harness.session.submit(question, values: ["question_0": .string("Pear"), "question_0_custom": .string("")])
        #expect(problems.isEmpty)
        #expect(harness.session.elicitations.isEmpty)
        #expect(!harness.session.isAwaitingUser)
        #expect(harness.events == [.agent(.activity)])
        try await waitUntil("the answer arrives") { agent.response(to: .int(1)) != nil }
        #expect(agent.response(to: .int(1)) == .success(["action": "accept", "content": ["question_0": "Pear"]]))
        #expect(record(harness.session)?.outcome == .answered([ChatQuestionAnswer(label: "Fruit", value: "Pear tree")]))
        await harness.session.shutDown()
    }

    @Test func invalidValuesAreNotSentAndTheProblemsComeBack() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Ask")
        try agent.requestForm(id: .int(1), properties: #"{"name":{"type":"string","minLength":3},"age":{"type":"integer","minimum":0}}"#, required: #"["name"]"#)
        try await waitUntil("the question shows") { harness.session.elicitations.count == 1 }
        let question = try #require(harness.session.elicitations.first)

        let problems = await harness.session.submit(question, values: ["age": .number(-1.5)])
        #expect(problems == ["name": .required, "age": .notAnInteger])
        #expect(harness.session.elicitations == [question])
        #expect(record(harness.session)?.outcome == .pending)

        // The decline is the first answer the agent gets: nothing went out before it.
        await harness.session.decline(question)
        try await waitUntil("the answer arrives") { !agent.responses.isEmpty }
        #expect(agent.responses.map(\.id) == [.int(1)])
        #expect(agent.response(to: .int(1)) == .success(["action": "decline"]))
        #expect(record(harness.session)?.outcome == .declined)
        await harness.session.shutDown()
    }

    @Test func anAgentThatQuitTakesTheDraftsOfItsQuestionsWithIt() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Ask")
        try agent.requestForm(id: .int(0), properties: Self.fruit)
        try await waitUntil("the question shows") { harness.session.elicitations.count == 1 }
        let question = try #require(harness.session.elicitations.first)
        let drafts = harness.session.viewState.questions
        drafts.update(question) { $0.touch("question_0") }
        #expect(drafts.draft(for: question) != QuestionDraft(question))

        agent.close()
        try await waitUntil("the chat ends") { harness.session.phase.ending != nil }
        #expect(drafts.draft(for: question) == QuestionDraft(question))
    }

    @Test func cancellingTheTurnAnswersOpenQuestions() async throws {
        let (harness, agent) = try await started()
        let prompt = try await harness.send("Ask")
        try agent.requestForm(id: .int(1), properties: Self.fruit)
        try await waitUntil("the question shows") { harness.session.elicitations.count == 1 }

        await harness.session.cancel()
        #expect(harness.session.elicitations.isEmpty)
        #expect(record(harness.session)?.outcome == .cancelled)
        try await waitUntil("the answer arrives") { agent.response(to: .int(1)) != nil }
        #expect(agent.response(to: .int(1)) == .success(["action": "cancel"]))
        try agent.finishPrompt(prompt, stopReason: "cancelled")
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(agent.responses.count == 1)
        await harness.session.shutDown()
    }

    @Test func dismissingAnswersCancel() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Ask")
        try agent.requestForm(id: .int(1), properties: Self.fruit)
        try await waitUntil("the question shows") { harness.session.elicitations.count == 1 }
        await harness.session.dismiss(try #require(harness.session.elicitations.first))
        try await waitUntil("the answer arrives") { agent.response(to: .int(1)) != nil }
        #expect(agent.response(to: .int(1)) == .success(["action": "cancel"]))
        #expect(record(harness.session)?.outcome == .cancelled)
        await harness.session.shutDown()
    }

    @Test func aPageThatIsNotOnTheWebIsDeclined() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Connect")
        try agent.requestURL(id: .int(1), elicitationId: "e1", url: "file:///etc/hosts")
        try await waitUntil("the question shows") { harness.session.elicitations.count == 1 }
        let question = try #require(harness.session.elicitations.first)
        #expect(question.content == .url(URL(string: "file:///etc/hosts")!, elicitationId: "e1"))

        #expect(await harness.session.acceptURL(of: question) == nil)
        #expect(harness.session.elicitations.isEmpty)
        try await waitUntil("the answer arrives") { agent.response(to: .int(1)) != nil }
        #expect(agent.response(to: .int(1)) == .success(["action": "decline"]))
        #expect(record(harness.session)?.outcome == .declined)
        await harness.session.shutDown()
    }

    @Test func aPageStaysUntilTheAgentSaysItIsDone() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Connect")
        try agent.requestURL(id: .int(1), elicitationId: "e1", url: "https://example.com/auth?x=1")
        try await waitUntil("the question shows") { harness.session.elicitations.count == 1 }
        let question = try #require(harness.session.elicitations.first)

        #expect(await harness.session.acceptURL(of: question) == URL(string: "https://example.com/auth?x=1"))
        #expect(harness.session.elicitations.map(\.isAwaitingCompletion) == [true])
        #expect(harness.session.isAwaitingUser)
        #expect(record(harness.session)?.outcome == .openedLink)
        try await waitUntil("the answer arrives") { agent.response(to: .int(1)) != nil }
        #expect(agent.response(to: .int(1)) == .success(["action": "accept"]))
        // A second agreement sends nothing more.
        #expect(await harness.session.acceptURL(of: question) == nil)

        let questions = harness.session.viewState.questions
        let wasShownAsDone = Locked(false)
        withObservationTracking {
            _ = questions.finished
        } onChange: {
            wasShownAsDone.withLock { $0 = true }
        }
        try agent.completeElicitation("unknown")
        try agent.completeElicitation("e1")
        try await waitUntil("the question leaves") { harness.session.elicitations.isEmpty }
        #expect(record(harness.session)?.outcome == .openedLink)
        #expect(agent.responses.count == 1)
        // The card says "Done" for a moment, then leaves.
        #expect(wasShownAsDone.withLock { $0 })
        // On a busy Mac the moment can be over by now.
        if let finished = questions.finished { #expect(finished.id == question.id) }
        try await waitUntil("done is shown no longer") { questions.finished == nil }
        await harness.session.shutDown()
    }

    @Test func waitingForAPageCanBeGivenUpWithoutAnotherAnswer() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Connect")
        try agent.requestURL(id: .int(1), elicitationId: "e1", url: "https://example.com")
        try await waitUntil("the question shows") { harness.session.elicitations.count == 1 }
        let question = try #require(harness.session.elicitations.first)
        _ = await harness.session.acceptURL(of: question)
        await harness.session.dismiss(question)
        #expect(harness.session.elicitations.isEmpty)
        #expect(record(harness.session)?.outcome == .openedLink)
        // Given up, not done: no "Done".
        #expect(harness.session.viewState.questions.finished == nil)
        try await waitUntil("the answer arrives") { agent.response(to: .int(1)) != nil }
        #expect(agent.response(to: .int(1)) == .success(["action": "accept"]))
        #expect(agent.responses.count == 1)
        await harness.session.shutDown()
    }

    @Test func aQuestionWhileOpeningTheSessionHoldsTheDeadline() async throws {
        var script = ScriptedAgent.Script()
        script.newSession = [.silent]
        // This limit also applies to `initialize`, and the question has to be there before it runs out.
        // On a busy Mac that can take longer.
        for limit in [1, 5, 20] {
            let harness = ChatHarness(script: script, timing: ChatSession.Timing(request: .seconds(limit)), features: Self.features)
            let session = harness.session
            let start = Task { await session.start() }
            try await waitUntil("the session is asked for") {
                harness.latestAgent?.requests(ACPMethod.sessionNew).isEmpty == false || session.phase.failure != nil
            }
            guard session.phase.failure == nil else { continue }
            let agent = try harness.agent()
            let newSession = try #require(agent.requests(ACPMethod.sessionNew).first)
            let scope = switch newSession.id {
            case let .int(value): String(value)
            case let .string(value): "\"\(value)\""
            }
            // Fails when the start was given up on just now.
            try? agent.requestElicitation(id: .string("q"), params: #"{"requestId":\#(scope),"mode":"url","elicitationId":"mcp-1","url":"https://example.com/oauth","message":"Authenticate with MCP server docs"}"#)
            try await waitUntil("the question shows") { session.elicitations.count == 1 || session.phase.failure != nil }
            guard session.phase.failure == nil else { continue }
            #expect(session.elicitations.first?.sessionId == nil)
            #expect(session.isAwaitingUser)

            try await waitUntil("the deadline came and held", timeout: .seconds(60)) { session.heldDeadlines > 0 }
            #expect(session.phase == .starting(.connecting))

            // The agent finishes on its own: the question goes with the request it was tied to.
            try agent.send(.response(id: newSession.id, result: .success(["sessionId": "s-new"])))
            await start.value
            // Once the question is gone the limit starts over.
            if limit < 20, session.phase.failure != nil { continue }
            #expect(session.phase == .ready)
            try await waitUntil("the question leaves") { session.elicitations.isEmpty }
            try await waitUntil("the answer arrives") { agent.response(to: .string("q")) != nil }
            #expect(agent.response(to: .string("q")) == .success(["action": "cancel"]))
            #expect(record(session)?.outcome == .cancelled)
            await session.shutDown()
            return
        }
        Issue.record("the question never came in time")
    }

    /// What a held deadline waits on: it ends once the last question is gone.
    @Test func waitingForQuestionsEndsWhenTheLastOneIsAnswered() async throws {
        let question = ChatPreviewSamples.choiceQuestion
        let session = ChatSession(previewAgentName: "Fake Agent", phase: .ready, elicitations: [question, ChatPreviewSamples.linkQuestion])
        let finished = Locked(false)
        let waiting = Task {
            await session.waitUntilNoElicitations()
            finished.withLock { $0 = true }
        }
        try await waitUntil("it waits") { !session.elicitationWaiters.isEmpty }
        await session.decline(question)
        #expect(!finished.withLock { $0 })
        await session.dismiss(ChatPreviewSamples.linkQuestion)
        await waiting.value
        #expect(finished.withLock { $0 })
        #expect(!session.isAwaitingUser)
    }

    @Test func requestsOfBothKindsQueueInTheOrderTheyCame() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Go")
        try agent.requestPermission(id: .int(1), sessionId: "s-new", toolCall: ["toolCallId": "run-1", "title": "Run make", "kind": "execute"])
        try await waitUntil("the permission shows") { harness.session.permissionRequests.count == 1 }
        try agent.requestForm(id: .int(2), message: "Which fruit?", properties: Self.fruit)
        try agent.requestPermission(id: .int(3), sessionId: "s-new", toolCall: ["toolCallId": "run-2", "title": "Run test", "kind": "execute"])
        try await waitUntil("all show") { harness.session.pendingRequestCount == 3 }
        #expect(harness.session.isAwaitingUser)

        let first = try #require(harness.session.permissionRequests.first)
        #expect(harness.session.pendingRequest == .permission(first))
        harness.clearEvents()
        await harness.session.respond(to: first, optionId: "allow")
        let question = try #require(harness.session.elicitations.first)
        #expect(harness.session.pendingRequest == .elicitation(question))
        #expect(harness.events == [.agent(.attentionRequested(.question, message: "Which fruit?", request: "2"))])

        harness.clearEvents()
        await harness.session.decline(question)
        #expect(harness.session.pendingRequest?.id == .int(3))
        #expect(harness.events == [.agent(.attentionRequested(.permission, message: "Run test", request: "3"))])
        #expect(harness.session.pendingRequestCount == 1)
        await harness.session.shutDown()
    }

    @Test func theTurnsEndAnswersWhatIsStillOpenOfBothKinds() async throws {
        let (harness, agent) = try await started()
        let prompt = try await harness.send("Go")
        try agent.requestPermission(id: .int(1), sessionId: "s-new", toolCall: ["toolCallId": "run-1"])
        try agent.requestForm(id: .int(2), properties: Self.fruit)
        try await waitUntil("both show") { harness.session.pendingRequestCount == 2 }

        try agent.finishPrompt(prompt)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(!harness.session.isAwaitingUser)
        #expect(record(harness.session)?.outcome == .cancelled)
        try await waitUntil("both are answered") { agent.responses.count == 2 }
        #expect(agent.response(to: .int(1)) == .success(["outcome": ["outcome": "cancelled"]]))
        #expect(agent.response(to: .int(2)) == .success(["action": "cancel"]))
        await harness.session.shutDown()
    }

    @Test func theAgentCanWithdrawAQuestion() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Go")
        try agent.requestForm(id: .int(1), properties: Self.fruit)
        try await waitUntil("the question shows") { harness.session.elicitations.count == 1 }
        try agent.withdraw(.int(1))
        try await waitUntil("the question leaves") { harness.session.elicitations.isEmpty }
        #expect(record(harness.session)?.outcome == .cancelled)
        try await waitUntil("the answer arrives") { agent.response(to: .int(1)) != nil }
        #expect(agent.response(to: .int(1)) == .success(["action": "cancel"]))
        await harness.session.shutDown()
    }

    @Test func aQuestionForAnotherSessionIsCancelled() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Go")
        try agent.requestForm(id: .int(1), sessionId: "elsewhere", properties: Self.fruit)
        try await waitUntil("it is answered") { agent.response(to: .int(1)) != nil }
        #expect(agent.response(to: .int(1)) == .success(["action": "cancel"]))
        #expect(harness.session.elicitations.isEmpty)
        #expect(record(harness.session) == nil)
        await harness.session.shutDown()
    }

    @Test func aRequiredFieldOfAnUnknownKindCannotBeAnswered() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Go")
        try agent.requestForm(id: .int(1), properties: #"{"photo":{"type":"image"},"note":{"type":"string"}}"#, required: #"["photo"]"#)
        try await waitUntil("the question shows") { harness.session.elicitations.count == 1 }
        let question = try #require(harness.session.elicitations.first)
        #expect(!question.isAnswerable)
        #expect(await harness.session.submit(question, values: ["note": .string("hi")]) == ["photo": .unsupported])
        #expect(agent.responses.isEmpty)
        await harness.session.shutDown()
    }

    @Test func withoutTheFeatureTheAgentIsToldTheMethodIsUnknown() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        #expect(agent.requests(ACPMethod.initialize).first?.params["clientCapabilities"]?["elicitation"] == nil)
        try agent.requestForm(id: .int(1), properties: Self.fruit)
        try await waitUntil("it is answered") { agent.response(to: .int(1)) != nil }
        #expect(agent.response(to: .int(1)).flatMap { if case let .failure(error) = $0 { error.code } else { nil } } == JSONRPCError.methodNotFound)
        #expect(harness.session.elicitations.isEmpty)
        await harness.session.shutDown()
    }

    @Test func theConnectionClosingClearsEverything() async throws {
        let (harness, agent) = try await started()
        try await harness.send("Go")
        try agent.requestForm(id: .int(1), properties: Self.fruit)
        try await waitUntil("the question shows") { harness.session.elicitations.count == 1 }
        agent.close()
        try await waitUntil("the chat ends") { harness.session.phase.ending != nil }
        #expect(harness.session.elicitations.isEmpty)
        #expect(record(harness.session)?.outcome == .cancelled)
    }
}
