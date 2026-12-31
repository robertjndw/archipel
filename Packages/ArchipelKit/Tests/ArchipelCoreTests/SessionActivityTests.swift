import Testing
@testable import ArchipelCore

struct SessionActivityTests {
    struct Row: CustomTestStringConvertible {
        var from: SessionStatus
        var event: AgentEvent
        var to: SessionStatus
        var testDescription: String { "\(from) + \(event) -> \(to)" }
    }

    static let transitions: [Row] = [
        Row(from: .notStarted, event: .launched, to: .starting),
        Row(from: .starting, event: .sessionStarted, to: .finished),
        Row(from: .notStarted, event: .sessionStarted, to: .finished),
        Row(from: .working, event: .sessionStarted, to: .working),
        Row(from: .needsAttention(.permission), event: .sessionStarted, to: .needsAttention(.permission)),
        Row(from: .finished, event: .promptSubmitted, to: .working),
        Row(from: .needsAttention(.permission), event: .promptSubmitted, to: .working),
        Row(from: .needsAttention(.question), event: .activity, to: .working),
        Row(from: .working, event: .attentionRequested(.permission, message: nil), to: .needsAttention(.permission)),
        Row(from: .working, event: .turnFinished(message: nil), to: .finished),
        Row(from: .working, event: .terminalNotification(title: "t", body: "b"), to: .needsAttention(.question)),
        Row(from: .starting, event: .terminalNotification(title: "t", body: "b"), to: .needsAttention(.question)),
        Row(from: .needsAttention(.permission), event: .terminalNotification(title: "t", body: "b"), to: .needsAttention(.permission)),
        Row(from: .finished, event: .terminalNotification(title: "t", body: "b"), to: .finished),
        Row(from: .notStarted, event: .terminalNotification(title: "t", body: "b"), to: .notStarted),
        Row(from: .working, event: .bell, to: .working),
        Row(from: .working, event: .processExited(code: 2), to: .exited(code: 2)),
        Row(from: .exited(code: 0), event: .activity, to: .exited(code: 0)),
        Row(from: .exited(code: 0), event: .turnFinished(message: nil), to: .exited(code: 0)),
        Row(from: .exited(code: 1), event: .launched, to: .starting),
        Row(from: .working, event: .agentLeft, to: .finished),
        Row(from: .needsAttention(.permission), event: .agentLeft, to: .finished),
        Row(from: .finished, event: .agentLeft, to: .finished),
        Row(from: .exited(code: 0), event: .agentLeft, to: .exited(code: 0)),
        Row(from: .working, event: .attentionReminder(.permission, message: nil), to: .needsAttention(.permission)),
        Row(from: .needsAttention(.question), event: .attentionReminder(.permission, message: nil), to: .needsAttention(.question)),
        Row(from: .working, event: .turnInterrupted, to: .finished),
        Row(from: .needsAttention(.permission), event: .turnInterrupted, to: .finished),
        Row(from: .starting, event: .turnInterrupted, to: .starting),
        Row(from: .exited(code: 0), event: .turnInterrupted, to: .exited(code: 0)),
    ]

    @Test(arguments: transitions)
    func transition(_ row: Row) {
        var activity = SessionActivity(status: row.from)
        activity.apply(row.event, isBeingViewed: true)
        #expect(activity.status == row.to)
    }

    @Test func messagesAreStored() {
        var activity = SessionActivity(status: .working)
        activity.apply(.attentionRequested(.permission, message: "run rm?"), isBeingViewed: true)
        #expect(activity.lastMessage == "run rm?")
        activity.apply(.turnFinished(message: "done"), isBeingViewed: true)
        #expect(activity.lastMessage == "done")
        activity.apply(.terminalNotification(title: "t", body: "body"), isBeingViewed: true)
        #expect(activity.lastMessage == "body")
        #expect(activity.status == .finished)
    }

    @Test func unreadEvenWhenOnScreen() {
        // The window can be open with nobody in front of it.
        for event in [
            AgentEvent.attentionRequested(.question, message: nil),
            .turnFinished(message: nil),
            .processExited(code: 0),
            .processExited(code: 1),
        ] {
            for onScreen in [false, true] {
                var activity = SessionActivity(status: .working)
                activity.apply(event, isBeingViewed: onScreen)
                #expect(activity.unread, "\(event), on screen: \(onScreen)")
            }
        }
    }

    @Test func aNewPromptClearsUnread() {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: nil), isBeingViewed: false)
        #expect(activity.unread)
        activity.apply(.promptSubmitted, isBeingViewed: false)
        #expect(!activity.unread)
        #expect(activity.status == .working)
    }

    @Test func workingAndStartingNeverMarkUnread() {
        var activity = SessionActivity()
        activity.apply(.launched, isBeingViewed: false)
        activity.apply(.sessionStarted, isBeingViewed: false)
        activity.apply(.promptSubmitted, isBeingViewed: false)
        #expect(!activity.unread)
    }

    @Test func bellOnlyMarksUnread() {
        var activity = SessionActivity(status: .working)
        activity.apply(.bell, isBeingViewed: false)
        #expect(activity.unread)
        #expect(activity.status == .working)

        var viewed = SessionActivity(status: .working)
        viewed.apply(.bell, isBeingViewed: true)
        #expect(!viewed.unread)
    }

    @Test func markViewedKeepsStatus() {
        var activity = SessionActivity(status: .working)
        activity.apply(.attentionRequested(.permission, message: nil), isBeingViewed: false)
        activity.markViewed()
        #expect(!activity.unread)
        #expect(activity.status == .needsAttention(.permission))
    }

    @Test func needsUser() {
        #expect(SessionActivity(status: .needsAttention(.question)).needsUser)
        #expect(!SessionActivity(status: .finished).needsUser)
    }

    @Test func relaunchResetsExitedSession() {
        var activity = SessionActivity(status: .exited(code: 1), unread: true, lastMessage: "old")
        activity.apply(.launched, isBeingViewed: false)
        #expect(activity == SessionActivity(status: .starting))
    }

    @Test func onlyAFinishedTurnCountsAsDone() {
        var activity = SessionActivity()
        activity.apply(.launched, isBeingViewed: true)
        activity.apply(.sessionStarted, isBeingViewed: true)
        #expect(activity.status == .finished)
        #expect(!activity.completedTurn)

        activity.apply(.promptSubmitted, isBeingViewed: true)
        activity.apply(.turnFinished(message: nil), isBeingViewed: true)
        #expect(activity.completedTurn)

        activity.apply(.promptSubmitted, isBeingViewed: true)
        #expect(!activity.completedTurn)
        activity.apply(.turnFinished(message: nil), isBeingViewed: true)
        activity.apply(.launched, isBeingViewed: true)
        #expect(!activity.completedTurn)
    }

    @Test func aServerDoesNotHoldBackAFinishedTurn() {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: "Server is up", tasks: [BackgroundTask(id: "a")]), isBeingViewed: false)
        #expect(activity.showsProgress)
        #expect(!activity.unread)

        // It never exits, so the result has to be announced regardless.
        activity.apply(.backgroundTasksAreServers(["a"]), isBeingViewed: false)
        #expect(activity.backgroundTasks == 1)
        #expect(activity.unread)
        #expect(!activity.showsProgress)
        #expect(activity.hasWorkInFlight)

        // Already known, so the next turn isn't held back.
        activity.apply(.promptSubmitted, isBeingViewed: false)
        activity.apply(.turnFinished(message: nil, tasks: [BackgroundTask(id: "a")]), isBeingViewed: false)
        #expect(activity.unread)
        #expect(!activity.showsProgress)
    }

    @Test(arguments: [BackgroundTask.Kind.command, .job])
    func workLeftRunningHoldsBackAFinishedTurn(kind: BackgroundTask.Kind) {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: "Started", tasks: [BackgroundTask(id: "a", kind: kind)]), isBeingViewed: false)
        #expect(activity.showsProgress)
        #expect(activity.attention == .working)
        #expect(!activity.unread)
        // A command may never end, and must not silence other tabs or keep the Mac awake.
        #expect(activity.isBusy == (kind == .job))

        // Claude starts another turn when it ends, and that one has the result.
        activity.apply(.promptSubmitted, isBeingViewed: false)
        activity.apply(.turnFinished(message: "Done", tasks: []), isBeingViewed: false)
        #expect(!activity.showsProgress)
        #expect(activity.unread)
    }

    @Test func aTeamThatStaysAroundDoesNotHoldBackAFinishedTurn() {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: nil, tasks: [BackgroundTask(id: "a", kind: .standing)]), isBeingViewed: false)
        #expect(activity.unread)
        #expect(!activity.showsProgress)
    }

    /// Claude on this Mac sends an empty list, whatever its commands on the machine do.
    @Test func whatOnlyTheAppKnowsToBeRunningOutlivesTheAgentsList() {
        let commands = [BackgroundTask(id: "bash_1", kind: .standing)]
        var activity = SessionActivity(status: .working)
        activity.apply(.backgroundTasksChanged(commands), isBeingViewed: false)
        #expect(activity.status == .working)
        activity.apply(AgentEvent.turnFinished(message: "Started it", subagents: [], tasks: []).listing(commands), isBeingViewed: false)
        #expect(activity.backgroundTasks == 1 && activity.hasWorkInFlight)
        #expect(activity.unread && !activity.showsProgress)
        activity.markViewed()
        activity.apply(.backgroundTasksChanged([]), isBeingViewed: false)
        #expect(!activity.hasWorkInFlight && !activity.unread)

        #expect(AgentEvent.turnFinished(message: nil).listing(commands) == .turnFinished(message: nil))
        #expect(AgentEvent.activity.listing(commands) == .activity)
    }

    @Test func aQuestionShowsWhileWorkIsLeftRunning() {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: nil, tasks: [BackgroundTask(id: "a", kind: .job)]), isBeingViewed: false)
        activity.apply(.attentionRequested(.permission, message: "Bash", subagent: "w"), isBeingViewed: false)
        #expect(activity.attention == .needsUser)
        activity.apply(.subagentActivity(id: "w"), isBeingViewed: false)
        #expect(activity.attention == .working)
    }

    @Test func aFailedTurnIsNoResult() {
        var activity = SessionActivity(status: .working)
        activity.apply(.backgroundTaskStarted(BackgroundTask(id: "w", kind: .job)), isBeingViewed: false)
        activity.apply(.turnFailed(message: "API Error: Rate limit reached"), isBeingViewed: false)
        #expect(activity.status == .finished)
        #expect(activity.failedTurn)
        #expect(!activity.completedTurn)
        #expect(activity.lastMessage == "API Error: Rate limit reached")
        #expect(activity.attention == .failed)
        #expect(activity.needsMe)
        #expect(!activity.showsProgress)

        // Once seen, the running work shows again. The error is kept.
        activity.markViewed()
        #expect(activity.attention == .working)
        activity.apply(.backgroundTasksEnded(["w"]), isBeingViewed: false)
        #expect(activity.attention == nil)
        #expect(activity.failedTurn)

        activity.apply(.promptSubmitted, isBeingViewed: false)
        #expect(!activity.failedTurn)
    }

    @Test func aSubagentsAnswerDoesNotReopenAFailedTurn() {
        var activity = SessionActivity(status: .working)
        activity.apply(.subagentStarted(id: "a"), isBeingViewed: false)
        activity.apply(.turnFailed(message: nil), isBeingViewed: false)
        activity.apply(.attentionRequested(.permission, message: "Bash", subagent: "a"), isBeingViewed: false)
        #expect(activity.attention == .needsUser)
        activity.apply(.subagentActivity(id: "a"), isBeingViewed: false)
        #expect(activity.status == .finished)
        #expect(activity.failedTurn)
    }

    @Test func aTurnThatFailsKeepsWhatItStarted() {
        var activity = SessionActivity(status: .working)
        activity.apply(.backgroundTaskStarted(BackgroundTask(id: "a")), isBeingViewed: false)
        #expect(activity.status == .working)
        activity.apply(.turnFinished(message: nil), isBeingViewed: false)
        #expect(activity.showsProgress)
        #expect(!activity.unread)
    }

    @Test func aWorkflowStoppedAfterAnInterruptedTurnEndsQuietly() {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: nil, tasks: [BackgroundTask(id: "w", kind: .job)]), isBeingViewed: false)
        activity.apply(.promptSubmitted, isBeingViewed: false)
        activity.apply(.turnInterrupted, isBeingViewed: false)
        #expect(activity.isUnfinished)
        activity.apply(.backgroundTasksEnded(["w"]), isBeingViewed: false)
        #expect(!activity.isUnfinished)
        #expect(!activity.unread)
    }

    @Test func anInterruptedTurnDoesNotWaitForCommands() {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: nil, tasks: [BackgroundTask(id: "a")]), isBeingViewed: false)
        activity.apply(.promptSubmitted, isBeingViewed: false)
        activity.apply(.turnInterrupted, isBeingViewed: false)
        #expect(!activity.showsProgress)
        activity.apply(.backgroundTasksEnded(["a"]), isBeingViewed: false)
        #expect(!activity.unread)
    }

    @Test func backgroundTasksFollowTheLatestReport() {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: nil, tasks: [BackgroundTask(id: "a"), BackgroundTask(id: "b")]), isBeingViewed: false)
        // StopFailure and Codex say nothing about background work.
        activity.apply(.turnFinished(message: nil), isBeingViewed: false)
        #expect(activity.backgroundTasks == 2)
        activity.apply(.turnFinished(message: nil, tasks: []), isBeingViewed: false)
        #expect(activity.backgroundTasks == 0)
        #expect(!activity.hasWorkInFlight)

        activity.apply(.turnFinished(message: nil, tasks: [BackgroundTask(id: "a")]), isBeingViewed: false)
        activity.apply(.processExited(code: 0), isBeingViewed: false)
        #expect(activity.backgroundTasks == 0)
    }

    @Test func agentLeavingAShellDropsItsTurnAndWork() {
        var activity = SessionActivity(status: .working)
        activity.apply(.subagentStarted(id: "a"), isBeingViewed: false)
        activity.apply(.turnFinished(message: "done", tasks: [BackgroundTask(id: "a"), BackgroundTask(id: "b")]), isBeingViewed: false)
        #expect(activity.completedTurn)

        activity.apply(.agentLeft, isBeingViewed: false)
        #expect(activity.status == .finished)
        // The shell prompt has no turn to show, and the agent's background tasks went with it.
        #expect(!activity.completedTurn)
        #expect(activity.subagents.count == 0)
        #expect(activity.backgroundTasks == 0)
        #expect(!activity.hasWorkInFlight)
    }

    @Test func backgroundSubagentsKeepTheSpinnerAfterTheTurnEnds() {
        var activity = SessionActivity(status: .working)
        activity.apply(.subagentStarted(id: "a"), isBeingViewed: false)
        activity.apply(.turnFinished(message: "done"), isBeingViewed: false)
        #expect(activity.status == .finished)
        #expect(activity.showsProgress)

        // A pending request replaces the spinner while the subagent keeps running.
        activity.apply(.attentionRequested(.permission, message: nil, subagent: "a"), isBeingViewed: false)
        #expect(!activity.showsProgress)
        activity.apply(.subagentActivity(id: "a"), isBeingViewed: false)
        #expect(activity.showsProgress)

        activity.apply(.subagentFinished(id: "a"), isBeingViewed: false)
        #expect(!activity.showsProgress)
        #expect(SessionActivity(status: .starting).showsProgress)
    }

    // MARK: Who asked

    private func turnWithSubagents(_ ids: String...) -> SessionActivity {
        var activity = SessionActivity(status: .working)
        for id in ids { activity.apply(.subagentStarted(id: id), isBeingViewed: false) }
        return activity
    }

    @Test func anotherSubagentsToolCallDoesNotAnswerARequest() {
        var activity = turnWithSubagents("a", "b")
        activity.apply(.attentionRequested(.permission, message: "Bash: make deploy", subagent: "a"), isBeingViewed: false)
        #expect(activity.pendingRequest?.requester == .subagent("a"))

        // "b" runs in parallel and keeps calling tools while "a" waits for the user.
        activity.apply(.subagentActivity(id: "b"), isBeingViewed: false)
        activity.apply(.subagentStarted(id: "c"), isBeingViewed: false)
        activity.apply(.subagentFinished(id: "b"), isBeingViewed: false)
        #expect(activity.status == .needsAttention(.permission))
        #expect(activity.lastMessage == "Bash: make deploy")

        activity.apply(.subagentActivity(id: "a"), isBeingViewed: false)
        #expect(activity.status == .working)
        #expect(activity.pendingRequests.isEmpty)
    }

    @Test func theMainAgentsToolCallDoesNotAnswerASubagentsRequest() {
        var activity = turnWithSubagents("a")
        activity.apply(.attentionRequested(.permission, message: nil, subagent: "a"), isBeingViewed: false)
        activity.apply(.activity, isBeingViewed: false)
        #expect(activity.status == .needsAttention(.permission))
        #expect(activity.needsUser)

        activity.apply(.subagentActivity(id: "a"), isBeingViewed: false)
        #expect(activity.status == .working)
    }

    @Test func aSubagentsToolCallDoesNotAnswerTheMainAgentsRequest() {
        var activity = turnWithSubagents("a")
        activity.apply(.attentionRequested(.permission, message: nil), isBeingViewed: false)
        activity.apply(.subagentActivity(id: "a"), isBeingViewed: false)
        #expect(activity.status == .needsAttention(.permission))

        // The tool that was allowed reports back.
        activity.apply(.activity, isBeingViewed: false)
        #expect(activity.status == .working)
    }

    @Test func aSubagentThatLeavesTakesItsRequestAlong() {
        var during = turnWithSubagents("a", "b")
        during.apply(.attentionRequested(.permission, message: nil, subagent: "a"), isBeingViewed: false)
        during.apply(.subagentFinished(id: "a"), isBeingViewed: false)
        #expect(during.status == .working)

        var after = turnWithSubagents("a")
        after.apply(.turnFinished(message: nil), isBeingViewed: false)
        after.apply(.attentionRequested(.permission, message: nil, subagent: "a"), isBeingViewed: false)
        after.apply(.subagentFinished(id: "a"), isBeingViewed: false)
        #expect(after.status == .finished)
        #expect(after.unread)
    }

    @Test func aRealAnswerClearsARequestWhoeverAsked() {
        for (event, asker) in [(AgentEvent.promptSubmitted, "a"), (.turnFinished(message: nil), nil), (.turnFinished(message: nil, subagents: []), "a")] {
            var activity = turnWithSubagents("a")
            activity.apply(.attentionRequested(.permission, message: nil, subagent: asker), isBeingViewed: false)
            activity.apply(event, isBeingViewed: false)
            #expect(!activity.needsUser, "\(event)")
            #expect(activity.pendingRequests.isEmpty, "\(event)")
        }
    }

    @Test func aNewRequestReplacesWhoIsWaiting() {
        var activity = turnWithSubagents("a", "b")
        activity.apply(.attentionRequested(.permission, message: "first", subagent: "a"), isBeingViewed: false)
        activity.apply(.attentionRequested(.permission, message: "second", subagent: "b"), isBeingViewed: false)
        activity.apply(.subagentActivity(id: "a"), isBeingViewed: false)
        #expect(activity.status == .needsAttention(.permission))
        activity.apply(.subagentActivity(id: "b"), isBeingViewed: false)
        #expect(activity.status == .working)
    }

    @Test func aReminderKeepsTheRequestItFollows() {
        var activity = turnWithSubagents("a")
        activity.apply(.attentionRequested(.permission, message: "Bash: make deploy", subagent: "a"), isBeingViewed: false)
        // Claude's notification for the same prompt: less detail, and nothing about who asked.
        activity.apply(.attentionReminder(.permission, message: "Claude needs your permission to use Bash"), isBeingViewed: false)
        #expect(activity.lastMessage == "Bash: make deploy")
        #expect(activity.pendingRequest?.requester == .subagent("a"))
        activity.apply(.activity, isBeingViewed: false)
        #expect(activity.needsUser)
    }

    @Test func aPreparedRequestNeverShownLeavesTheSessionWorking() {
        var activity = SessionActivity(status: .working)
        // Codex with automatic review: the request is described, decided without the user, run.
        activity.apply(.attentionPrepared(.permission, message: "Bash: git push"), isBeingViewed: false)
        #expect(activity.status == .working)
        #expect(!activity.unread)
        #expect(activity.lastMessage == nil)
        activity.apply(.activity, isBeingViewed: false)
        // A prompt that comes up later is not that request.
        activity.apply(.attentionConfirmed(.permission, message: "Approval requested by docs"), isBeingViewed: false)
        #expect(activity.pendingRequest == .init(reason: .permission, summary: "Approval requested by docs", requester: .unknown, isPartial: true))
    }

    @Test func aConfirmedPromptShowsTheRequestPreparedForIt() {
        var activity = turnWithSubagents("a")
        activity.apply(.attentionPrepared(.permission, message: "Bash: ls"), isBeingViewed: false)
        activity.apply(.attentionPrepared(.permission, message: "Bash: make deploy", subagent: "a", isPartial: true), isBeingViewed: false)
        activity.apply(.attentionConfirmed(.permission, message: "Approval requested: make deploy"), isBeingViewed: false)
        #expect(activity.status == .needsAttention(.permission))
        #expect(activity.unread)
        #expect(activity.pendingRequest == .init(reason: .permission, summary: "Bash: make deploy", requester: .subagent("a"), isPartial: true))
        // The main agent's own tool call does not answer the subagent's prompt.
        activity.apply(.activity, isBeingViewed: false)
        #expect(activity.needsUser)
        activity.apply(.subagentActivity(id: "a"), isBeingViewed: false)
        #expect(activity.status == .working)
    }

    @Test func aPreparedRequestDoesNotOutliveItsTurn() {
        var activity = SessionActivity(status: .working)
        activity.apply(.attentionPrepared(.permission, message: "Bash: git push"), isBeingViewed: false)
        activity.apply(.turnFinished(message: "Done."), isBeingViewed: false)
        activity.apply(.promptSubmitted, isBeingViewed: false)
        activity.apply(.attentionConfirmed(.permission, message: "Codex wants to edit a.swift"), isBeingViewed: false)
        #expect(activity.lastMessage == "Codex wants to edit a.swift")
        #expect(!activity.canAnswerUnseen)
    }

    @Test func aReminderStandsInForAMissingRequest() {
        var activity = SessionActivity(status: .working)
        activity.apply(.attentionReminder(.permission, message: "Claude needs your permission to use Bash"), isBeingViewed: false)
        #expect(activity.status == .needsAttention(.permission))
        #expect(activity.lastMessage == "Claude needs your permission to use Bash")
        #expect(activity.unread)
        // It does not say what would be approved.
        #expect(!activity.canAnswerUnseen)
    }

    // MARK: Interrupted turns

    @Test func anInterruptedTurnIsOverWithoutAResult() {
        var activity = turnWithSubagents("a")
        activity.apply(.backgroundTasksChanged([BackgroundTask(id: "a")]), isBeingViewed: false)
        activity.apply(.turnInterrupted, isBeingViewed: false)
        #expect(activity.status == .finished)
        #expect(!activity.completedTurn)
        // The user pressed Esc in that terminal, so there is nothing to call them back for.
        #expect(!activity.unread)
        // Subagents the turn was waiting on went with it, and nothing reports their stop.
        #expect(activity.subagents.count == 0)
        #expect(!activity.isBusy)
    }

    @Test func aDismissedRequestIsOverToo() {
        var activity = turnWithSubagents("a")
        activity.apply(.attentionRequested(.permission, message: nil, subagent: "a"), isBeingViewed: false)
        activity.markViewed()
        activity.apply(.turnInterrupted, isBeingViewed: false)
        #expect(activity.status == .finished)
        #expect(activity.pendingRequests.isEmpty)
        #expect(!activity.hasWorkInFlight)
    }

    // MARK: A request nobody claimed

    private let reminder = AgentEvent.attentionReminder(.permission, message: "Claude needs your permission to use Bash")

    @Test func anySubagentsToolCallAnswersARequestNobodyClaimed() {
        // The request hook never came, so the reminder is all there is, and it does not say that
        // it was subagent "a" asking. Its next tool call is the only sign of the answer.
        var activity = turnWithSubagents("a", "b")
        activity.apply(reminder, isBeingViewed: false)
        #expect(activity.pendingRequest?.requester == .unknown)
        activity.apply(.subagentActivity(id: "a"), isBeingViewed: false)
        #expect(activity.status == .working)
        #expect(activity.pendingRequests.isEmpty)

        var afterTheTurn = turnWithSubagents("a")
        afterTheTurn.apply(.turnFinished(message: nil), isBeingViewed: false)
        afterTheTurn.apply(reminder, isBeingViewed: false)
        afterTheTurn.apply(.subagentActivity(id: "a"), isBeingViewed: false)
        #expect(afterTheTurn.status == .finished)
    }

    @Test func theMainAgentsToolCallAnswersARequestNobodyClaimed() {
        var activity = turnWithSubagents("a")
        activity.apply(reminder, isBeingViewed: false)
        activity.apply(.activity, isBeingViewed: false)
        #expect(activity.status == .working)
    }

    @Test func aSubagentLeavingSaysNothingAboutARequestNobodyClaimed() {
        var activity = turnWithSubagents("a", "b")
        activity.apply(reminder, isBeingViewed: false)
        activity.apply(.subagentFinished(id: "b"), isBeingViewed: false)
        #expect(activity.status == .needsAttention(.permission))
    }

    @Test func theRequestItselfReplacesItsStandIn() {
        var activity = turnWithSubagents("a")
        activity.apply(reminder, isBeingViewed: false)
        activity.apply(.attentionRequested(.permission, message: "Bash: make deploy", subagent: "a"), isBeingViewed: false)
        #expect(activity.pendingRequests.map(\.requester) == [.subagent("a")])
    }

    // MARK: More than one request

    private func request(_ summary: String, from subagent: String? = nil, isPartial: Bool = false) -> AgentEvent {
        .attentionRequested(.permission, message: summary, subagent: subagent, isPartial: isPartial)
    }

    @Test func aSecondRequestIsNewsAlthoughTheStatusStays() {
        var activity = turnWithSubagents("a", "b")
        activity.apply(request("Bash: ls", from: "a"), isBeingViewed: false)
        activity.markViewed()
        let first = activity

        activity.apply(request("Bash: rm -rf build", from: "b"), isBeingViewed: false)
        #expect(activity.status == first.status)
        #expect(activity.asksSomethingNew(since: first))
        #expect(activity.unread)
        #expect(activity.pendingRequest?.summary == "Bash: rm -rf build")
        #expect(activity.pendingRequest?.requester == .subagent("b"))
        #expect(activity.pendingRequests.count == 2)
    }

    @Test func theSameRequestAgainIsNotNews() {
        var activity = turnWithSubagents("a")
        activity.apply(request("Bash: ls", from: "a"), isBeingViewed: false)
        activity.markViewed()
        let first = activity
        activity.apply(reminder, isBeingViewed: false)
        activity.apply(.subagentActivity(id: "b"), isBeingViewed: false)
        activity.apply(.bell, isBeingViewed: true)
        #expect(!activity.asksSomethingNew(since: first))
        #expect(!activity.unread)
        #expect(SessionActivity(status: .working).asksSomethingNew(since: first) == false)
        #expect(first.asksSomethingNew(since: SessionActivity(status: .working)))
    }

    @Test func aChangedSummaryFromTheSameAskerIsNews() {
        var activity = SessionActivity(status: .working)
        activity.apply(request("Bash: ls"), isBeingViewed: false)
        let first = activity
        activity.apply(request("Bash: rm -rf build"), isBeingViewed: false)
        #expect(activity.asksSomethingNew(since: first))
        // Calls made side by side wait in line, and either could be the one on screen.
        #expect(activity.pendingRequests.count == 2)
        #expect(!activity.canAnswerUnseen)
        activity.apply(request("Bash: rm -rf build"), isBeingViewed: false)
        #expect(activity.pendingRequests.count == 2)
    }

    @Test func onlyASingleCompleteRequestCanBeAnsweredUnseen() {
        var activity = turnWithSubagents("a", "b")
        activity.apply(request("Bash: ls", from: "a"), isBeingViewed: false)
        #expect(activity.canAnswerUnseen)
        // Nothing says which of the two prompts the terminal is showing.
        activity.apply(request("Bash: rm -rf build", from: "b"), isBeingViewed: false)
        #expect(!activity.canAnswerUnseen)
        activity.apply(.subagentActivity(id: "b"), isBeingViewed: false)
        #expect(activity.canAnswerUnseen)

        var partial = SessionActivity(status: .working)
        partial.apply(request("Bash: ls…", isPartial: true), isBeingViewed: false)
        #expect(!partial.canAnswerUnseen)
        #expect(!SessionActivity(status: .working).canAnswerUnseen)
    }

    @Test func theRequestStillWaitingIsShownOnceTheNewerOneIsAnswered() {
        var activity = turnWithSubagents("a", "b")
        activity.apply(request("Bash: ls", from: "a"), isBeingViewed: false)
        activity.apply(request("Bash: rm -rf build", from: "b"), isBeingViewed: false)
        activity.markViewed()
        let both = activity

        activity.apply(.subagentActivity(id: "b"), isBeingViewed: false)
        #expect(activity.status == .needsAttention(.permission))
        #expect(activity.lastMessage == "Bash: ls")
        #expect(activity.pendingRequest?.requester == .subagent("a"))
        #expect(activity.asksSomethingNew(since: both))
        #expect(activity.unread)
    }

    @Test func answeringFromTheAppLeavesTheOtherRequestWaiting() {
        var activity = turnWithSubagents("a", "b")
        activity.apply(request("Bash: ls", from: "a"), isBeingViewed: false)
        activity.apply(request("Bash: rm -rf build", from: "b"), isBeingViewed: false)

        activity.resolveRequest(to: .working)
        #expect(activity.status == .needsAttention(.permission))
        #expect(activity.pendingRequest?.summary == "Bash: ls")
        #expect(activity.unread)

        activity.resolveRequest(to: .finished)
        #expect(activity.status == .finished)
        #expect(activity.pendingRequests.isEmpty)
        #expect(!activity.unread)
    }

    @Test func aStatusWrittenFromOutsideLeavesNoRequestBehind() {
        var activity = turnWithSubagents("a")
        activity.apply(request("Bash: ls", from: "a"), isBeingViewed: false)
        activity.status = .working
        #expect(activity.pendingRequests.isEmpty)
        // With the asker forgotten, the main agent's next request is not mistaken for a second one.
        activity.apply(request("Bash: pwd"), isBeingViewed: false)
        #expect(activity.canAnswerUnseen)
    }

    // MARK: Calls side by side

    @Test func aCallThatEndsAnswersOnlyItsOwnRequest() {
        var activity = SessionActivity(status: .working)
        activity.apply(request("WebFetch: https://b.example"), isBeingViewed: false)
        let asking = activity
        activity.apply(.toolFinished(call: "Read: a.swift"), isBeingViewed: false)
        activity.apply(.backgroundTaskStarted(BackgroundTask(id: "t"), call: "Bash: make"), isBeingViewed: false)
        #expect(activity.pendingRequests == asking.pendingRequests)
        #expect(activity.status == .needsAttention(.permission))
        // The notice that follows is about the same prompt.
        activity.apply(reminder, isBeingViewed: false)
        #expect(!activity.asksSomethingNew(since: asking))

        activity.apply(.toolFinished(call: "WebFetch: https://b.example"), isBeingViewed: false)
        #expect(activity.status == .working)
    }

    /// Claude announces the second of two calls while the prompt of the first is up.
    @Test func aCallThatStartsLeavesTheRequestOnScreen() {
        var activity = SessionActivity(status: .working)
        activity.apply(request("WebFetch: https://a.example"), isBeingViewed: false)
        activity.apply(.toolStarted(call: "WebFetch: https://b.example"), isBeingViewed: false)
        #expect(activity.status == .needsAttention(.permission))
        #expect(activity.canAnswerUnseen)
        activity.apply(request("WebFetch: https://b.example"), isBeingViewed: false)
        #expect(activity.pendingRequests.map(\.summary) == ["WebFetch: https://a.example", "WebFetch: https://b.example"])
        #expect(!activity.canAnswerUnseen)

        var subagent = turnWithSubagents("a")
        subagent.apply(request("Bash: make", from: "a"), isBeingViewed: false)
        subagent.apply(.subagentActivity(id: "a", startedCall: "Read: a.swift"), isBeingViewed: false)
        #expect(subagent.needsUser)
    }

    /// Turning a request down is not reported, so the next call of whoever asked is the only sign of it.
    @Test func onlyACallOfWhoeverAskedIsWorthALook() {
        var activity = turnWithSubagents("a", "b")
        activity.apply(request("Bash: make", from: "a"), isBeingViewed: false)
        #expect(activity.mayHaveBeenAnswered(before: .subagentActivity(id: "a", startedCall: "Read: a.swift")))
        #expect(activity.mayHaveBeenAnswered(before: .subagentActivity(id: "a", finishedCall: "Read: a.swift")))
        #expect(!activity.mayHaveBeenAnswered(before: .subagentActivity(id: "a")))
        #expect(!activity.mayHaveBeenAnswered(before: .subagentActivity(id: "b", startedCall: "Read: a.swift")))
        #expect(!activity.mayHaveBeenAnswered(before: .toolStarted(call: "Read: a.swift")))

        var question = SessionActivity(status: .working)
        question.apply(.attentionRequested(.question, message: "Which one?", isPartial: true), isBeingViewed: false)
        #expect(question.mayHaveBeenAnswered(before: .toolStarted(call: "Bash: ls")))
        #expect(!question.mayHaveBeenAnswered(before: .toolFinished(call: "Bash: ls")))
        #expect(!SessionActivity(status: .working).mayHaveBeenAnswered(before: .toolStarted(call: "Bash: ls")))
    }

    @Test func aCallThatStartsAnswersWhatNamesNoCall() {
        for asked in [AgentEvent.attentionRequested(.question, message: "Region?", namesCall: false), .attentionRequested(.permission, message: nil), reminder] {
            var activity = SessionActivity(status: .working)
            activity.apply(asked, isBeingViewed: false)
            activity.apply(.toolStarted(call: "Bash: ls"), isBeingViewed: false)
            #expect(activity.status == .working, "\(asked)")
        }
        var idle = SessionActivity(status: .finished, completedTurn: true)
        idle.apply(.toolStarted(call: "Bash: ls"), isBeingViewed: false)
        #expect(idle.status == .working && !idle.completedTurn)
    }

    @Test func aPreparedRequestIsDroppedOnceTheNextCallStarts() {
        var activity = SessionActivity(status: .working)
        activity.apply(.attentionPrepared(.permission, message: "Bash: git push"), isBeingViewed: false)
        activity.apply(.toolStarted(call: "Bash: ls"), isBeingViewed: false)
        activity.apply(.attentionConfirmed(.permission, message: "Approval requested by docs"), isBeingViewed: false)
        #expect(activity.pendingRequest?.requester == .unknown)
        #expect(!activity.canAnswerUnseen)
    }

    @Test func requestsWithIdsAreClosedOneByOne() {
        func asks(_ id: String, _ message: String) -> AgentEvent {
            .attentionRequested(.permission, message: message, request: id, closesByID: true)
        }
        var activity = SessionActivity(status: .working)
        // Two subagents can ask for the same thing.
        for (id, message) in [("1", "date"), ("2", "date"), ("3", "uptime")] { activity.apply(asks(id, message), isBeingViewed: false) }
        #expect(activity.pendingRequests.map(\.id) == ["1", "2", "3"])
        activity.apply(asks("3", "uptime -p"), isBeingViewed: false)
        #expect(activity.pendingRequests.count == 3)
        activity.markViewed()

        activity.apply(.requestClosed(id: "1"), isBeingViewed: false)
        #expect(activity.pendingRequests.map(\.id) == ["2", "3"])
        // The one shown is the same as before.
        #expect(!activity.unread)
        activity.apply(.requestClosed(id: "3"), isBeingViewed: false)
        #expect(activity.pendingRequest?.id == "2" && activity.lastMessage == "date" && activity.unread)
        activity.apply(.requestClosed(id: "elsewhere"), isBeingViewed: false)
        #expect(activity.needsUser)
        activity.apply(.requestClosed(id: "2"), isBeingViewed: false)
        #expect(activity.status == .working)

        activity.apply(.turnFinished(message: "Done"), isBeingViewed: false)
        activity.apply(.requestClosed(id: "2"), isBeingViewed: false)
        #expect(activity.status == .finished && activity.completedTurn)
    }

    /// A chat's agent only reports the request it is showing.
    @Test func aRequestWithAnIdReplacesTheOneBefore() {
        var activity = SessionActivity(status: .working)
        for id in ["1", "2"] { activity.apply(.attentionRequested(.permission, message: id, request: id), isBeingViewed: false) }
        #expect(activity.pendingRequests.map(\.id) == ["2"])
    }

    @Test func aSubagentsCallAnswersOnlyItsOwnRequest() {
        var activity = turnWithSubagents("a")
        activity.apply(request("Bash: make", from: "a"), isBeingViewed: false)
        activity.apply(.subagentActivity(id: "a", finishedCall: "Read: a.swift"), isBeingViewed: false)
        #expect(activity.needsUser)
        activity.apply(.subagentActivity(id: "a", finishedCall: "Bash: make"), isBeingViewed: false)
        #expect(activity.status == .working)
    }

    @Test func answeringOneOfTwoCallsLeavesTheOther() {
        var activity = SessionActivity(status: .working)
        activity.apply(request("WebFetch: https://a.example"), isBeingViewed: false)
        activity.apply(request("WebFetch: https://b.example"), isBeingViewed: false)
        activity.apply(.toolFinished(call: "WebFetch: https://a.example"), isBeingViewed: false)
        #expect(activity.pendingRequest?.summary == "WebFetch: https://b.example")
        #expect(activity.canAnswerUnseen)
        // The next call shows that everything before it was dealt with.
        activity.apply(.activity, isBeingViewed: false)
        #expect(activity.status == .working)
    }

    @Test func aQuestionThatNamesNoCallIsAnsweredByAny() {
        var activity = SessionActivity(status: .working)
        activity.apply(.attentionRequested(.question, message: "docs asks for input", namesCall: false), isBeingViewed: false)
        // A call that asks twice asks one after the other.
        activity.apply(.attentionRequested(.question, message: "Region?", namesCall: false), isBeingViewed: false)
        #expect(activity.pendingRequests.map(\.summary) == ["Region?"])
        activity.apply(.toolFinished(call: "mcp__docs__search"), isBeingViewed: false)
        #expect(activity.status == .working)
    }

    @Test func aCallThatEndsLeavesAnotherPreparedRequest() {
        var activity = SessionActivity(status: .working)
        activity.apply(.attentionPrepared(.permission, message: "Bash: git push"), isBeingViewed: false)
        activity.apply(.toolFinished(call: "Bash: ls"), isBeingViewed: false)
        activity.apply(.attentionConfirmed(.permission, message: "Approval requested"), isBeingViewed: false)
        #expect(activity.pendingRequest?.summary == "Bash: git push")
    }

    // MARK: Where an answer leads

    @Test func aBackgroundSubagentsRequestOutlivesTheTurn() {
        let ends: [(AgentEvent, String?)] = [
            (.turnFinished(message: "Started it", subagents: ["a"]), "Started it"), (.turnFinished(message: nil), nil), (.turnFailed(message: "Rate limit"), "Rate limit"),
        ]
        for (end, message) in ends {
            var activity = turnWithSubagents("a")
            activity.apply(request("Bash: make", from: "a"), isBeingViewed: false)
            activity.apply(end, isBeingViewed: false)
            #expect(activity.status == .needsAttention(.permission), "\(end)")
            #expect(activity.pendingRequest?.summary == "Bash: make")
            #expect(activity.lastMessage == "Bash: make")

            activity.apply(.subagentActivity(id: "a", finishedCall: "Bash: make"), isBeingViewed: false)
            #expect(activity.status == .finished)
            activity.apply(.subagentFinished(id: "a"), isBeingViewed: false)
            #expect(activity.unread && !activity.showsProgress)
            #expect(activity.lastMessage == message)
        }
    }

    @Test func aRequestAfterTheTurnGivesItsResultBack() {
        var asking = turnWithSubagents("a")
        asking.apply(.turnFinished(message: "Started it", subagents: ["a"]), isBeingViewed: false)
        asking.apply(request("Bash: make", from: "a"), isBeingViewed: false)
        #expect(asking.lastMessage == "Bash: make")

        var answers = [asking, asking, asking]
        answers[0].promptLeftScreen(isDismissal: false)
        answers[1].resolveRequest(to: .working)
        answers[2].apply(.attentionSettled, isBeingViewed: false)
        for activity in answers { #expect(activity.lastMessage == "Started it") }
    }

    @Test func anAnswerAfterAnInterruptedTurnStartsNoNewOne() {
        var activity = turnWithSubagents("a")
        activity.apply(.turnInterrupted, isBeingViewed: false)
        activity.apply(.subagentActivity(id: "a"), isBeingViewed: false)
        activity.apply(request("Bash: make", from: "a"), isBeingViewed: false)
        var allowed = activity
        activity.apply(.subagentActivity(id: "a", finishedCall: "Bash: make"), isBeingViewed: false)
        activity.apply(.subagentFinished(id: "a"), isBeingViewed: false)
        #expect(activity.status == .finished && !activity.showsProgress)

        // The same from a notification's Allow.
        allowed.resolveRequest(to: .working)
        #expect(allowed.status == .finished)
    }

    @Test func allowingFromTheAppAfterTheTurnKeepsItsResult() {
        var activity = turnWithSubagents("a")
        activity.apply(.turnFinished(message: "Done"), isBeingViewed: false)
        activity.apply(request("Bash: make", from: "a"), isBeingViewed: false)
        activity.resolveRequest(to: .working)
        #expect(activity.status == .finished && activity.completedTurn)
        // Without a request, what the user sent is a new prompt.
        activity.resolveRequest(to: .working)
        #expect(activity.status == .working)
    }

    @Test func aPromptThatLeftTheScreenWasAnswered() {
        var activity = turnWithSubagents("a")
        activity.apply(request("WebFetch: https://a.example"), isBeingViewed: false)
        activity.apply(request("WebFetch: https://b.example"), isBeingViewed: false)
        var dismissed = activity
        activity.promptLeftScreen(isDismissal: false)
        #expect(activity.status == .working && !activity.unread && activity.pendingRequests.isEmpty)
        // Esc makes the agent drop the turn with the request.
        dismissed.promptLeftScreen(isDismissal: true)
        #expect(dismissed.status == .finished && !dismissed.completedTurn)

        // The main agent goes on when a subagent is told no.
        activity.apply(request("Bash: make", from: "a"), isBeingViewed: false)
        activity.promptLeftScreen(isDismissal: true)
        #expect(activity.status == .working)
        activity.apply(.turnFinished(message: nil), isBeingViewed: false)
        activity.apply(request("Bash: make", from: "a"), isBeingViewed: false)
        activity.promptLeftScreen(isDismissal: false)
        #expect(activity.status == .finished)

        let idle = activity
        activity.promptLeftScreen(isDismissal: true)
        #expect(activity == idle)
    }

    @Test func whatARequestIsForIsNoSecondRequest() {
        // Without hooks the cleared progress shows that Claude asks, and its notification what.
        var activity = SessionActivity(status: .working)
        activity.apply(.attentionRequested(.permission, message: nil), isBeingViewed: false)
        activity.markViewed()
        let bare = activity
        activity.apply(reminder, isBeingViewed: false)
        #expect(activity.pendingRequest?.summary == "Claude needs your permission to use Bash")
        #expect(activity.lastMessage == "Claude needs your permission to use Bash")
        #expect(activity.pendingRequests.count == 1)
        #expect(!activity.asksSomethingNew(since: bare))
        #expect(!activity.unread)
    }

    // MARK: Messages

    @Test func messagesAreMadeSafeToShow() {
        let hostile = "Done.\n\u{202E}txt.exe\u{1B}[2J\u{0}  see\tbelow"
        let shown = "Done. txt.exe [2J see below"
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: hostile), isBeingViewed: false)
        #expect(activity.lastMessage == shown)
        activity.apply(.attentionReminder(.permission, message: hostile), isBeingViewed: false)
        #expect(activity.pendingRequest?.summary == shown)
        activity.apply(.attentionRequested(.question, message: hostile + "?"), isBeingViewed: false)
        #expect(activity.lastMessage == shown + "?")
        activity.apply(.terminalNotification(title: "t", body: hostile + "!"), isBeingViewed: false)
        #expect(activity.lastMessage == shown + "!")
        #expect(SessionActivity(status: .finished, lastMessage: hostile).lastMessage == shown)
    }

    @Test func aRunawayMessageIsCutShort() {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: String(repeating: "a", count: 50_000)), isBeingViewed: false)
        #expect(activity.lastMessage == String(repeating: "a", count: 500) + "…")
        // Nothing left to show is the same as no message.
        activity.apply(.turnFinished(message: "\u{200B}\n"), isBeingViewed: false)
        #expect(activity.lastMessage == nil)
    }

    @Test func aLateInterruptionLeavesBackgroundSubagentsAlone() {
        var activity = turnWithSubagents("a")
        activity.apply(.turnFinished(message: "done"), isBeingViewed: false)
        activity.markViewed()
        let finished = activity
        activity.apply(.turnInterrupted, isBeingViewed: false)
        #expect(activity == finished)
        #expect(activity.subagents.count == 1)

        // The subagent leaving is still what announces the turn's result.
        activity.apply(.subagentFinished(id: "a"), isBeingViewed: false)
        #expect(activity.unread)
    }

    @Test func aLateInterruptionDoesNotUndoAFinishedTurn() {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: "done"), isBeingViewed: false)
        activity.apply(.turnInterrupted, isBeingViewed: false)
        #expect(activity.status == .finished)
        #expect(activity.completedTurn)
        #expect(activity.unread)
    }

    @Test func aRequestTheUserStoppedIsNotLeftUnread() {
        var activity = SessionActivity(status: .working)
        activity.apply(.attentionRequested(.permission, message: "make"), isBeingViewed: false)
        #expect(activity.unread)
        activity.apply(.turnInterrupted, isBeingViewed: false)
        #expect(!activity.unread)
    }

    @Test func aTurnWithoutTextDropsWhatWasSaidBefore() {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: "All tests pass"), isBeingViewed: false)
        activity.apply(.promptSubmitted, isBeingViewed: false)
        activity.apply(.turnFinished(message: nil), isBeingViewed: false)
        #expect(activity.lastMessage == nil)
    }

    @Test func aSettledRequestGoesBackToTheFinishedTurn() {
        var activity = SessionActivity(status: .working)
        activity.apply(.attentionSettled, isBeingViewed: false)
        #expect(activity.status == .working)
        activity.apply(.turnFinished(message: "Done"), isBeingViewed: false)
        activity.apply(.attentionRequested(.permission, message: "make", request: "1"), isBeingViewed: false)
        #expect(activity.pendingRequest?.id == "1")
        activity.apply(.attentionSettled, isBeingViewed: false)
        #expect(activity.status == .finished && activity.completedTurn && activity.unread)
        #expect(activity.pendingRequests.isEmpty)
    }

    @Test func aSettledRequestLeavesAFailedTurnUnread() {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFailed(message: "Rate limit"), isBeingViewed: false)
        activity.apply(.attentionRequested(.permission, message: "make", request: "1"), isBeingViewed: false)
        activity.apply(.attentionSettled, isBeingViewed: false)
        #expect(activity.status == .finished && activity.failedTurn && activity.unread)
    }
}
