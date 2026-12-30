import Foundation
import Testing
@testable import ArchipelCore

/// A run is announced through the events sessions use, so what matters is the status those events
/// leave behind: what the tab, the sidebar and a banner will show.
struct OrchestratorRunAttentionTests {
    private func run(_ phase: RunPhase, hold: RunHold? = nil, tasks: [PlanTask] = []) -> OrchestratorRun {
        OrchestratorRun(
            goal: "Migrate auth", phase: phase, hold: hold,
            plan: Plan(milestones: [Milestone(id: "M1", title: "Schema", tasks: tasks)])
        )
    }

    /// The status after walking through `states` from a fresh activity, nobody looking.
    private func activity(after states: [RunAttentionState]) -> SessionActivity {
        var activity = SessionActivity()
        var previous = RunAttentionState.idle
        for state in states {
            for event in RunAttention.events(from: previous, to: state) { activity.apply(event, isBeingViewed: false) }
            previous = state
        }
        return activity
    }

    @Test func aRunWithoutAGoalHasNothingToSay() {
        #expect(RunAttention.state(of: run(.planning), pendingPermission: nil) == .idle)
    }

    @Test func thePlannersTurnIsWorkAndItsAnswerIsAReply() {
        var planning = run(.planning)
        planning.agentSessions = [RunAgentSession(id: UUID(), role: .planner, agent: .claude, awaitingReply: true, isReady: true)]
        #expect(RunAttention.state(of: planning, pendingPermission: nil) == .working)
        planning.agentSessions[0].awaitingReply = false
        #expect(RunAttention.state(of: planning, pendingPermission: nil) == .replied(nil))
        planning.hold = .plannerNeedsUser(question: "Which database?")
        #expect(RunAttention.state(of: planning, pendingPermission: nil) == .waiting(.question, "Which database?"))
        planning.hold = .plannerNeedsUser(question: "")
        #expect(RunAttention.state(of: planning, pendingPermission: nil) == .waiting(.question, "The planner has a question for you."))
    }

    @Test func aPlannerStillStartingIsWorkNotTheUsersTurn() {
        var planning = run(.planning)
        planning.agentSessions = [RunAgentSession(id: UUID(), role: .planner, agent: .claude)]
        #expect(RunAttention.state(of: planning, pendingPermission: nil) == .working)
        planning.agentSessions[0].isReady = true
        planning.agentSessions[0].heldPrompt = .planner
        #expect(RunAttention.state(of: planning, pendingPermission: nil) == .working)
        planning.agentSessions[0].heldPrompt = nil
        #expect(RunAttention.state(of: planning, pendingPermission: nil) == .replied(nil))
        // A planner whose start failed is not still starting.
        planning.agentSessions[0].isReady = false
        planning.agentSessions[0].endedAt = orchestratorEpoch
        #expect(RunAttention.state(of: planning, pendingPermission: nil) == .replied(nil))
    }

    @Test func aQuestionInThePlannersChatWaitsForTheUser() {
        var planning = run(.planning)
        planning.agentSessions = [RunAgentSession(id: UUID(), role: .planner, agent: .claude, awaitingReply: true)]
        #expect(RunAttention.state(of: planning, pendingPermission: nil, pendingQuestion: "Which database?") == .waiting(.question, "Which database?"))
        #expect(RunAttention.state(of: planning, pendingPermission: "Run ls", pendingQuestion: "Which database?") == .waiting(.permission, "Run ls"))
    }

    @Test func aPlanToApproveWaitsForTheUser() {
        let ready = run(.awaitingPlanApproval, tasks: [PlanTask(id: "T1"), PlanTask(id: "T2")])
        #expect(RunAttention.state(of: ready, pendingPermission: nil) == .waiting(.question, "Plan ready: 2 tasks"))
    }

    @Test func executingIsWorkingAndAPermissionRequestOutranksIt() {
        #expect(RunAttention.state(of: run(.executing), pendingPermission: nil) == .working)
        #expect(RunAttention.state(of: run(.executing), pendingPermission: "Edit a.swift") == .waiting(.permission, "Edit a.swift"))
        let held = run(.executing, hold: .signOff(milestoneID: "M1"))
        #expect(RunAttention.state(of: held, pendingPermission: "Edit a.swift") == .waiting(.permission, "Edit a.swift"))
    }

    @Test func holdsThatNeedADecisionWaitAndNameWhatTheyAreAbout() {
        let tasks = [PlanTask(id: "T1", title: "Add schema")]
        let cases: [(RunHold, String)] = [
            (.blocker(taskID: "T1", question: "Keep the old column?"), "Add schema asks: Keep the old column?"),
            (.signOff(milestoneID: "M1"), "Schema is done. Look over the changes, then continue."),
            (.checkFailed(taskID: "T1"), "Add schema didn't pass its checks."),
            (.stalled(taskID: "T1"), "Add schema has gone quiet."),
            (.stalled(taskID: ""), "The agent has gone quiet."),
            (.limit(.sessions), "The run reached its limit of agent sessions."),
            (.limit(.replansWithoutProgress), "The run reached its limit of plan revisions without progress."),
            (
                .reviewCapReached(milestoneID: "M1"),
                "The review of Schema still finds problems after its last round. Continuing accepts the changes as they are."
            ),
            (.checkpointFailed(taskID: "", message: "Locked."), "The run's starting point couldn't be recorded in git. Locked."),
            (.checkpointFailed(taskID: "T1", message: "Locked."), "Add schema couldn't be recorded in git. Locked."),
            (.agentUnavailable(role: .reviewer, message: "Sign in to Codex."), "Sign in to Codex."),
            (.agentUnavailable(role: .reviewer, message: ""), "The reviewer's agent isn't available."),
            (.plannerNeedsUser(question: "Which database?"), "The planner asks: Which database?"),
        ]
        for (hold, message) in cases {
            #expect(RunAttention.state(of: run(.executing, hold: hold, tasks: tasks), pendingPermission: nil) == .waiting(.question, message))
        }
    }

    @Test func aPausedOrInterruptedRunIsQuiet() {
        #expect(RunAttention.state(of: run(.executing, hold: .userPaused), pendingPermission: nil) == .idle)
        #expect(RunAttention.state(of: run(.executing, hold: .interrupted), pendingPermission: nil) == .idle)
        #expect(RunAttention.state(of: run(.stopped), pendingPermission: "late request") == .idle)
    }

    @Test func aFinishedRunSaysHowMuchItDid() {
        let done = run(.completed, tasks: [PlanTask(id: "T1", status: .done), PlanTask(id: "T2", status: .dropped)])
        #expect(RunAttention.state(of: done, pendingPermission: nil) == .finished("1 task done"))
    }

    @Test func aFailedSaveStopsEverythingElseFromShowing() {
        let state = RunAttention.state(of: run(.executing), pendingPermission: nil, persistenceFailed: true)
        #expect(state == .waiting(.question, "This run couldn't be saved, so it has stopped."))
    }

    // MARK: What the events leave behind

    @Test func workingShowsAsWorking() {
        #expect(activity(after: [.working]).status == .working)
    }

    @Test func waitingShowsAsNeedingTheUserWithItsMessage() {
        let waiting = activity(after: [.working, .waiting(.question, "Plan ready: 3 tasks")])
        #expect(waiting.status == .needsAttention(.question))
        #expect(waiting.lastMessage == "Plan ready: 3 tasks")
        #expect(waiting.unread)
        #expect(activity(after: [.working, .waiting(.permission, "Edit a.swift")]).status == .needsAttention(.permission))
    }

    @Test func aSecondRequestIsNewsEvenWhileTheFirstWaits() {
        var activity = activity(after: [.working, .waiting(.question, "first")])
        activity.markViewed()
        let before = activity
        for event in RunAttention.events(from: .waiting(.question, "first"), to: .waiting(.question, "second")) {
            activity.apply(event, isBeingViewed: false)
        }
        #expect(activity.asksSomethingNew(since: before))
        #expect(activity.lastMessage == "second")
    }

    @Test func aResultIsUnreadWhetherItFollowsWorkOrArrivesFromRest() {
        for path in [[RunAttentionState.working, .finished("2 tasks done")], [.finished("2 tasks done")], [.replied(nil)]] {
            let result = activity(after: path)
            #expect(result.status == .finished)
            #expect(result.unread)
        }
    }

    @Test func aRunThatWasOverWhenItWasOpenedIsNoNews() throws {
        let reopened = try #require(RunAttention.activity(reopening: .finished("2 tasks done")))
        #expect(reopened.statusDescription == "Finished")
        #expect(reopened.attention == nil)
        #expect(reopened.lastMessage == "2 tasks done")
        #expect(RunAttention.activity(reopening: .waiting(.question, "Plan ready")) == nil)
        #expect(RunAttention.activity(reopening: .idle) == nil)
    }

    @Test func pausingEndsTheWorkWithoutAResult() {
        let paused = activity(after: [.working, .idle])
        #expect(paused.status == .finished)
        #expect(!paused.unread)
        #expect(!paused.needsUser)
        #expect(!activity(after: [.working, .waiting(.question, "x"), .idle]).needsUser)
    }

    @Test func nothingIsSentWhenNothingChanged() {
        #expect(RunAttention.events(from: .working, to: .working).isEmpty)
        #expect(RunAttention.events(from: .finished("a"), to: .idle).isEmpty)
    }
}
