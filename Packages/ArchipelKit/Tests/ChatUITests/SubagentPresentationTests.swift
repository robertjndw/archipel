@testable import ACPKit
@testable import ChatUI
import Foundation
import Testing

/// What subagent rows, their fold and the background work button say, from both sources: child
/// sessions the protocol exposes and Claude's grouping of steps under the call that started them.
@MainActor
struct SubagentPresentationTests {
    private func step(_ id: String, _ status: ToolCallStatus = .completed) -> ToolCall {
        ToolCall(toolCallId: id, title: "Read \(id).swift", kind: .read, status: status)
    }

    private func agentCall(_ id: String, _ status: ToolCallStatus = .inProgress, reply: String? = nil) -> ToolCall {
        var call = ToolCall(toolCallId: id, title: "Agent \(id)", kind: .think, status: status, content: reply.map { [.content(.text($0))] } ?? [])
        call.toolName = "Agent"
        return call
    }

    private func rooted() -> ChatTranscript {
        var transcript = ChatTranscript()
        transcript.sessionID = "root"
        transcript.appendUserPrompt([.text("Go")])
        return transcript
    }

    private func announce(_ transcript: inout ChatTranscript, _ id: String, state: SubagentState? = .running, cancel: Bool = false, on parent: String = "root") {
        transcript.apply(.subagent(SubagentUpdate(
            sessionId: id, title: .set("Child \(id)"),
            capabilities: cancel ? .set(SubagentCapabilities(cancel: true)) : .unchanged,
            state: state.map { .set($0) } ?? .unchanged
        )), from: parent)
    }

    // MARK: Notes

    @Test func theNoteSaysTheCurrentStepWhileRunningAndTheCountOnceDone() {
        let steps = (1...12).map { step("s\($0)") }
        #expect(SubagentStatus.note(phase: .running, steps: steps) == "Read s12.swift")
        #expect(SubagentStatus.note(phase: .running, steps: []) == nil)
        #expect(SubagentStatus.note(phase: .finished, steps: steps) == "12 steps")
        #expect(SubagentStatus.note(phase: .finished, steps: [step("a")]) == "1 step")
        #expect(SubagentStatus.note(phase: .finished, steps: []) == nil)
        #expect(SubagentStatus.note(phase: .needsAnswer, steps: steps) == "Needs your answer")
        // Unknown claims nothing about work going on, only what is known to have happened.
        #expect(SubagentStatus.note(phase: .unknown, steps: steps) == "12 steps")
    }

    @Test func theNoteNamesWhyASubagentStoppedShort() {
        let steps = [step("a"), step("b")]
        #expect(SubagentStatus.note(phase: .stopped(.outputLimit), steps: steps) == "Stopped at the output limit")
        #expect(SubagentStatus.note(phase: .stopped(.stepLimit), steps: steps) == "Stopped at the step limit")
        #expect(SubagentStatus.note(phase: .stopped(.declined), steps: steps) == "Declined")
        #expect(SubagentStatus.note(phase: .stopped(.cancelled), steps: steps) == "Canceled")
        #expect(SubagentStatus.note(phase: .stopped(.failed("Boom")), steps: steps) == "Failed")
        #expect(SubagentStatus.help(for: .stopped(.failed("Boom"))) == "Failed: Boom")
        #expect(SubagentStatus.help(for: .stopped(.failed(nil))) == "Failed")
    }

    // MARK: Phases

    @Test func reportedStatesMapToPhases() {
        let call = agentCall("a")
        func phase(_ state: SubagentState?, standIn: Bool = false, running: Bool = false, awaits: Bool = false) -> SubagentPhase {
            SubagentStatus.phase(of: call, state: state, isStandIn: standIn, isRunning: running, awaitsUser: awaits)
        }
        #expect(phase(.running) == .running)
        #expect(phase(.requiresAction) == .needsAnswer)
        #expect(phase(.running, awaits: true) == .needsAnswer)
        #expect(phase(.idle(stopReason: .endTurn, error: nil)) == .finished)
        #expect(phase(.idle(stopReason: nil, error: nil)) == .finished)
        #expect(phase(.idle(stopReason: .unknown("_custom"), error: nil)) == .finished)
        #expect(phase(.idle(stopReason: .maxTokens, error: nil)) == .stopped(.outputLimit))
        #expect(phase(.idle(stopReason: .maxTurnRequests, error: nil)) == .stopped(.stepLimit))
        #expect(phase(.idle(stopReason: .refusal, error: nil)) == .stopped(.declined))
        #expect(phase(.idle(stopReason: .cancelled, error: nil)) == .stopped(.cancelled))
        #expect(phase(.idle(stopReason: .error, error: JSONRPCError(code: 1, message: "Boom"))) == .stopped(.failed("Boom")))
        #expect(phase(.unknown) == .unknown)
        #expect(phase(.other("_paused", raw: .null)) == .unknown)
        // Unreported: the transcript's word on whether it runs, then the call's own outcome.
        #expect(phase(nil, running: true) == .running)
        #expect(phase(nil, standIn: true) == .unknown)
        #expect(phase(nil) == .unknown, "an open call whose subagent is not at work claims nothing")
    }

    @Test func aSubagentKnownOnlyFromItsCallFollowsTheCall() {
        #expect(SubagentStatus(call: agentCall("a", .inProgress)).phase == .running)
        #expect(SubagentStatus(call: agentCall("a", .completed)).phase == .finished)
        #expect(SubagentStatus(call: agentCall("a", .failed)).phase == .stopped(.failed(nil)))
        #expect(SubagentStatus(call: agentCall("a", .cancelled)).phase == .stopped(.cancelled))
        var background = agentCall("a", .completed)
        background.startedBackgroundSubagent = true
        #expect(SubagentStatus(call: background).phase == .running)
        #expect(SubagentStatus(call: agentCall("a")).canCancel == false)
    }

    @Test func onlyWorkGoingOnCanBeStopped() {
        #expect(SubagentStatus(sessionID: "c", phase: .running, canCancel: true).canCancel)
        #expect(SubagentStatus(sessionID: "c", phase: .needsAnswer, canCancel: true).canCancel)
        #expect(!SubagentStatus(sessionID: "c", phase: .finished, canCancel: true).canCancel)
        #expect(!SubagentStatus(sessionID: "c", phase: .unknown, canCancel: true).canCancel)
    }

    // MARK: Running window

    @Test func aRunningSubagentShowsItsLastFiveSteps() {
        #expect(SubagentStepWindow.window(count: 0) == (0, 0..<0))
        #expect(SubagentStepWindow.window(count: 3) == (0, 0..<3))
        #expect(SubagentStepWindow.window(count: 5) == (0, 0..<5))
        #expect(SubagentStepWindow.window(count: 12) == (7, 7..<12))
        #expect(SubagentStepWindow.earlierLine(7) == "7 earlier steps")
        #expect(SubagentStepWindow.earlierLine(1) == "1 earlier step")
    }

    // MARK: Groups

    @Test func theGroupSummaryCountsWhatIsGoingOn() {
        #expect(SubagentGroup.summary(of: [.running, .running, .running, .finished, .finished]) == "5 subagents, 3 running")
        #expect(SubagentGroup.summary(of: [.running, .needsAnswer, .finished, .finished]) == "4 subagents, 1 running, 1 needs your answer")
        #expect(SubagentGroup.summary(of: [.needsAnswer, .needsAnswer, .finished, .stopped(.failed(nil))]) == "4 subagents, 2 need your answer, 1 failed")
        #expect(SubagentGroup.summary(of: [.finished, .finished, .finished, .finished]) == "4 subagents")
        #expect(SubagentGroup.isWorking([.finished, .running]))
        #expect(!SubagentGroup.isWorking([.finished, .needsAnswer]))
        #expect(SubagentGroup.isOpen([.finished, .needsAnswer], openedByReader: false))
        #expect(!SubagentGroup.isOpen([.finished, .running], openedByReader: false))
        #expect(SubagentGroup.isOpen([.finished], openedByReader: true))
    }

    @Test func fourOrMoreSubagentsSideBySideFoldIntoOneLine() throws {
        var transcript = rooted()
        for id in ["c1", "c2", "c3", "c4", "c5"] { announce(&transcript, id) }
        announce(&transcript, "c4", state: .idle(stopReason: .endTurn, error: nil))
        announce(&transcript, "c5", state: .idle(stopReason: .endTurn, error: nil))
        let rows = ChatRow.rows(for: transcript, isTurnRunning: true)
        #expect(rows.count == 2)
        let fold = try #require(rows.last?.fold)
        #expect(fold.holdsSubagents)
        #expect(fold.summary == "5 subagents, 3 running")
        #expect(fold.isWorking)
        #expect(!fold.isOpen)
        #expect(fold.itemIDs == ["tool:subagent:c1", "tool:subagent:c2", "tool:subagent:c3", "tool:subagent:c4", "tool:subagent:c5"])

        let open = ChatRow.rows(for: transcript, isTurnRunning: true, openFolds: [fold.id])
        #expect(open.map(\.id) == [rows[0].id, fold.id, "tool:subagent:c1"])
        guard case let .tools(_, calls, _, subagents) = open[2] else {
            Issue.record("expected the subagents' rows")
            return
        }
        #expect(calls.count == 5)
        #expect(subagents.statuses["subagent:c1"]?.phase == .running)
        #expect(subagents.statuses["subagent:c5"]?.phase == .finished)
    }

    @Test func threeSubagentsStayRowsOfTheirOwn() {
        var transcript = rooted()
        for id in ["c1", "c2", "c3"] { announce(&transcript, id) }
        let rows = ChatRow.rows(for: transcript, isTurnRunning: true)
        #expect(rows.count == 2)
        #expect(rows.last?.id == "tool:subagent:c1")
        #expect(rows.allSatisfy { $0.fold == nil })
    }

    @Test func aGroupOpensItselfWhileOneOfItsSubagentsWaitsOnTheUser() {
        var transcript = rooted()
        for id in ["c1", "c2", "c3", "c4"] { announce(&transcript, id) }
        #expect(ChatRow.rows(for: transcript, isTurnRunning: true).last?.fold?.isOpen == false)
        // An open request is enough, whether or not the agent reported it.
        let asking = ChatRow.rows(for: transcript, isTurnRunning: true, awaiting: ["c2"])
        #expect(asking[1].fold?.isOpen == true)
        #expect(asking[1].fold?.summary == "4 subagents, 3 running, 1 needs your answer")
        announce(&transcript, "c3", state: .requiresAction)
        #expect(ChatRow.rows(for: transcript, isTurnRunning: true)[1].fold?.isOpen == true)
    }

    @Test func theReaderCanCloseAGroupThatOpenedItself() throws {
        var transcript = rooted()
        for id in ["c1", "c2", "c3", "c4"] { announce(&transcript, id) }
        var expanded: Set<String> = []
        var closed: Set<String> = []
        func fold(awaiting: Set<String>) throws -> ActivityFold {
            try #require(ChatRow.rows(for: transcript, isTurnRunning: true, openFolds: expanded, closedFolds: closed, awaiting: awaiting)[1].fold)
        }
        let asking = try fold(awaiting: ["c2"])
        #expect(asking.isOpen)
        // One click on the open line closes it, and the open request does not reopen it.
        FoldToggle.toggle(asking.id, isOpen: asking.isOpen, expanded: &expanded, closedFolds: &closed)
        #expect(try !fold(awaiting: ["c2"]).isOpen)
        // Once answered it stays closed rather than staying open from a click that changed nothing.
        #expect(try !fold(awaiting: []).isOpen)
        // Opened again, it is open as long as the reader wants, request or not.
        FoldToggle.toggle(asking.id, isOpen: false, expanded: &expanded, closedFolds: &closed)
        #expect(try fold(awaiting: ["c2"]).isOpen)
        #expect(try fold(awaiting: []).isOpen)
        FoldToggle.toggle(asking.id, isOpen: true, expanded: &expanded, closedFolds: &closed)
        #expect(try !fold(awaiting: []).isOpen)
        #expect(try !fold(awaiting: ["c2"]).isOpen)
    }

    @Test func closedByTheReaderWinsOverEverythingElse() {
        #expect(!SubagentGroup.isOpen([.needsAnswer], openedByReader: false, closedByReader: true))
        #expect(!SubagentGroup.isOpen([.needsAnswer], openedByReader: true, closedByReader: true))
        #expect(SubagentGroup.isOpen([.needsAnswer], openedByReader: false, closedByReader: false))
    }

    @Test func togglingFollowsWhatTheRowShows() {
        var expanded: Set<String> = []
        var closed: Set<String> = []
        FoldToggle.toggle("a", isOpen: false, expanded: &expanded, closedFolds: &closed)
        #expect(expanded == ["a"] && closed.isEmpty)
        FoldToggle.toggle("a", isOpen: true, expanded: &expanded, closedFolds: &closed)
        #expect(expanded.isEmpty && closed == ["a"])
        // Open without being in `expanded`: the click still closes it.
        FoldToggle.toggle("b", isOpen: true, expanded: &expanded, closedFolds: &closed)
        #expect(expanded.isEmpty && closed == ["a", "b"])
    }

    @Test func aNestedSubagentWaitingOnTheUserMarksTheRowItIsShownUnder() {
        var transcript = rooted()
        announce(&transcript, "c1")
        announce(&transcript, "g1", on: "c1")
        let rows = ChatRow.rows(for: transcript, isTurnRunning: true, awaiting: ["g1"])
        guard case let .tools(_, _, _, subagents) = rows.last else {
            Issue.record("expected the subagent's row")
            return
        }
        #expect(subagents.statuses["subagent:c1"]?.phase == .needsAnswer)
    }

    @Test func subagentsWithAReplyBetweenThemDoNotFoldTogether() {
        let items: [ChatItem] = [
            .userMessage(ChatMessage(id: "u", text: "Go")),
            .toolCall(agentCall("a")), .toolCall(agentCall("b")),
            .agentMessage(ChatMessage(id: "m", text: "Two more")),
            .agentMessage(ChatMessage(id: "empty")),
            .toolCall(agentCall("c")), .toolCall(agentCall("d")),
        ]
        #expect(ChatRow.rows(for: items, isTurnRunning: false).allSatisfy { $0.fold == nil })

        let together: [ChatItem] = [
            .userMessage(ChatMessage(id: "u", text: "Go")),
            .toolCall(agentCall("a", .completed)), .toolCall(agentCall("b", .completed)),
            .agentMessage(ChatMessage(id: "empty")),
            .toolCall(agentCall("c", .completed)), .toolCall(agentCall("d", .failed)),
            .agentMessage(ChatMessage(id: "m", text: "Done")),
        ]
        let rows = ChatRow.rows(for: together, isTurnRunning: false)
        #expect(rows.map(\.id) == ["u", "fold:tool:a", "m"])
        #expect(rows[1].fold?.summary == "4 subagents, 1 failed")
        #expect(rows[1].fold?.isWorking == false)
    }

    // MARK: Claude's own grouping

    @Test func aSubagentFromClaudesGroupingIsOneRowWithItsSteps() {
        var read = step("r", .inProgress)
        read.parentToolCallId = "a"
        let items: [ChatItem] = [.userMessage(ChatMessage(id: "u", text: "Go")), .toolCall(agentCall("a")), .toolCall(read)]
        let rows = ChatRow.rows(for: items, isTurnRunning: true)
        guard case let .tools(_, calls, steps, subagents) = rows[1] else {
            Issue.record("expected the subagent's row")
            return
        }
        #expect(calls.map(\.toolCallId) == ["a"])
        #expect(steps["a"]?.map(\.toolCallId) == ["r"])
        #expect(subagents.statuses["a"] == SubagentStatus(phase: .running))
    }

    // MARK: Background work

    @Test func theButtonSaysWhoWaitsOnTheUserWithoutShimmering() {
        #expect(BackgroundWorkLabel.text(count: 3, needingAnswer: 0) == "3 running")
        #expect(BackgroundWorkLabel.text(count: 3, needingAnswer: 1) == "1 needs you")
        #expect(BackgroundWorkLabel.text(count: 3, needingAnswer: 2) == "2 need you")
        #expect(BackgroundWorkLabel.isWorking(needingAnswer: 0))
        #expect(!BackgroundWorkLabel.isWorking(needingAnswer: 1))
    }

    @Test func backgroundEntriesPointAtTheRowThatShowsEachSubagent() {
        var transcript = rooted()
        transcript.apply(.toolCall(agentCall("launch")), from: "root")
        announce(&transcript, "c1", cancel: true)
        transcript.apply(.toolCallUpdate(ToolCallUpdate(toolCallId: "launch", content: [.session(sessionId: "c1")])), from: "root")
        announce(&transcript, "c2", state: .requiresAction)
        transcript.apply(.toolCall(step("x", .inProgress)), from: "c2")

        let entries = BackgroundWorkEntry.entries(in: transcript, awaiting: [])
        #expect(entries.map(\.id) == ["subagent:c1", "subagent:c2"])
        #expect(entries.map(\.itemID) == ["tool:launch", "tool:subagent:c2"])
        #expect(entries[0].status?.canCancel == true)
        #expect(entries[1].status?.phase == .needsAnswer)
        #expect(entries[1].steps.map(\.toolCallId) == ["x"])
    }

    @Test func aRequestIsAttributedToItsSubagentsTitle() {
        var transcript = rooted()
        announce(&transcript, "c1")
        transcript.apply(.subagent(SubagentUpdate(sessionId: "c2", description: .set("Look around"))), from: "root")
        transcript.apply(.subagent(SubagentUpdate(sessionId: "c3")), from: "root")
        #expect(transcript.attributionTitle(ofSubagent: nil) == nil)
        #expect(transcript.attributionTitle(ofSubagent: "c1") == "Child c1")
        #expect(transcript.attributionTitle(ofSubagent: "c2") == "Look around")
        #expect(transcript.attributionTitle(ofSubagent: "c3") == "Subagent")
    }

    // MARK: Find

    @Test func findSearchesASubagentsReplyAsTheRowShowsIt() {
        let call = agentCall("a", .completed, reply: "Found it.\n\nThe **retry** waits too little.")
        let fields = ChatFindSearch.fields(of: .toolCall(call), workingDirectory: nil)
        #expect(fields.first == FindField(text: "Agent a"))
        #expect(fields.dropFirst().map(\.isInDetails) == [true, true])
        #expect(fields.dropFirst().map(\.text) == ["Found it.", "The retry waits too little."])
    }
}
