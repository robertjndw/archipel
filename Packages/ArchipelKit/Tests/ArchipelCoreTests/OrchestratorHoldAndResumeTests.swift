import Foundation
import Testing
@testable import ArchipelCore

/// Regression tests for holds hiding results, prompts sent under a hold, and runs left with nothing
/// in flight and no hold. Each names the review item it covers.
struct OrchestratorHoldAndResumeTests {
    let threeTasks = makePlan(("M1", [
        makeTask("T1"),
        makeTask("T2", .readOnly, deps: ["T1"]),
        makeTask("T3", deps: ["T1"]),
    ]))
    let readers = makePlan(("M1", [makeTask("R1", .readOnly), makeTask("R2", .readOnly), makeTask("W1")]))

    // MARK: Item 1: a checkpoint failure always surfaces, and Resume asks again

    @Test func checkpointFailureBehindALimitHoldSurfacesAndResumeAsksAgain() {
        var d = RunDriver(settings: settings(.handsOff) { $0.replansPerRun = 0 })
        d.approve(threeTasks)
        d.finish("T1", Handoff(status: .failed))
        #expect(d.run.hold == .limit(.replans))
        #expect(d.send(.accept(taskID: "T1")).checkpoints == ["T1"])
        d.send(.checkpointFailed(taskID: "T1", message: "disk full"))
        #expect(d.run.hold == .checkpointFailed(taskID: "T1", message: "disk full"))
        #expect(d.run.pendingCheckpoint?.isRequested == false)
        let resumed = d.send(.resume)
        #expect(resumed.checkpoints == ["T1"])
        #expect(d.run.pendingCheckpoint?.isRequested == true)
        let next = d.send(.checkpointRecorded(taskID: "T1", sha: "sha-T1"))
        #expect(d.task("T1").status == .done)
        #expect(next.startedTasks == ["T2"])
    }

    @Test func checkpointFailureForOneTaskWhileAnotherAwaitsADecision() {
        var run = executingRun(makePlan(("M1", [makeTask("A", status: .failed), makeTask("B", status: .failed)])))
        run.settings.autonomy = .askEverything
        for (n, id) in ["A", "B"].enumerated() {
            let session = run.sessionID(ordinal: n + 1)
            run.agentSessions.append(RunAgentSession(id: session, role: .worker, taskID: id, agent: .claude, startedAt: orchestratorEpoch, endedAt: orchestratorEpoch))
            run.attempts.append(TaskAttempt(taskID: id, sessionID: session, startCheckpoint: "base", handoff: failingCheck(makeTask(id)), startedAt: orchestratorEpoch, endedAt: orchestratorEpoch))
        }
        run.hold = .checkFailed(taskID: "A")
        var d = RunDriver(run)
        #expect(d.send(.accept(taskID: "B")).checkpoints == ["B"])
        #expect(d.run.hold == .checkFailed(taskID: "A"))
        d.send(.checkpointFailed(taskID: "B", message: "locked"))
        #expect(d.run.hold == .checkpointFailed(taskID: "B", message: "locked"))
        #expect(d.send(.resume).checkpoints == ["B"])
        d.send(.checkpointRecorded(taskID: "B", sha: "sha-B"))
        #expect(d.task("B").status == .done)
        // The decision about A was never lost: it comes back from the run's state.
        #expect(d.run.hold == .checkFailed(taskID: "A"))
        #expect(d.send(.accept(taskID: "A")).checkpoints == ["A"])
    }

    @Test func relaunchedCheckpointIsAskedForAgainFromAnyResume() {
        var d = RunDriver(settings: settings(.handsOff))
        d.approve(threeTasks)
        d.send(.turnEnded(d.session(of: "T1"), .handoff(passing(d.task("T1")))))
        d.send(.relaunched)
        #expect(d.run.pendingCheckpoint?.isRequested == false)
        #expect(d.send(.resume).checkpoints == ["T1"])
        // A second resume does not ask twice while the request is out.
        #expect(d.send(.resume).checkpoints.isEmpty)
    }

    // MARK: Item 10: a stall never hides a harder hold and goes with its session

    @Test func stallDoesNotHideASignInHold() {
        var d = RunDriver()
        d.approve(readers)
        d.send(.stalled(d.session(of: "R1")))
        #expect(d.run.hold == .stalled(taskID: "R1"))
        d.send(.turnEnded(d.session(of: "R2"), .failed(.signInRequired)))
        #expect(d.run.hold == .agentUnavailable(role: .worker, message: "The agent needs you to sign in."))
        let out = d.finish("R1")
        #expect(out.launches.isEmpty)
        #expect(d.task("R2").status == .interrupted)
        #expect(d.run.hold == .agentUnavailable(role: .worker, message: "The agent needs you to sign in."))
    }

    @Test func stallDoesNotHideAStopFromTheChat() {
        var d = RunDriver()
        d.approve(readers)
        d.send(.stalled(d.session(of: "R1")))
        d.send(.turnEnded(d.session(of: "R2"), .failed(.cancelled)))
        #expect(d.run.hold == .userPaused)
        #expect(d.finish("R1").launches.isEmpty)
        #expect(d.task("R2").status == .interrupted)
    }

    @Test func stallClearsWhenItsSessionEnds() {
        var d = RunDriver()
        d.approve(readers)
        let session = d.session(of: "R1")
        d.send(.stalled(session))
        let out = d.send(.sessionEnded(session))
        #expect(d.run.hold == nil)
        // The lost turn is a crashed turn, retried once.
        #expect(out.startedTasks == ["R1"])
    }

    @Test func stallOnlyCountsForATurnTheEngineIsWaitingOn() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.send(.turnEnded(d.session(of: "T1"), .handoff(Handoff(status: .blocked, blocker: "?"))))
        #expect(d.send(.stalled(d.session(of: "T1"))).isEmpty)
    }

    // MARK: Items 4, 6 and 8: prompts under a hold, withheld prompts, repeated starts

    @Test func sessionStartedWhilePausedWaitsAndResumeSendsThePromptOnce() throws {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: threeTasks))))
        d.send(.approvePlan)
        let launched = d.send(.checkpointRecorded(taskID: nil, sha: "base"))
        let id = try #require(launched.launches.first?.sessionID)
        // Still starting, so there is no turn to cancel.
        #expect(d.send(.pause(now: true)) == [.persist])
        #expect(d.startSessions(launched).prompts.isEmpty)
        #expect(d.run.agentSession(id)?.heldPrompt == .worker(taskID: "T1"))
        #expect(d.send(.resume) == [.persist, .sendPrompt(id, .worker(taskID: "T1"))])
        #expect(d.run.agentSession(id)?.heldPrompt == nil)
        #expect(d.send(.resume).isEmpty)
        // Item 8: a repeated start report does not prompt again.
        #expect(d.send(.sessionStarted(id, AgentSessionInfo(agentSessionID: "agent-2"))).isEmpty)
    }

    @Test func repeatedSessionStartedDoesNotPromptAReviewerTwice() throws {
        var d = RunDriver()
        d.approve(makePlan(("M1", [makeTask("T1")])))
        let review = d.finish("T1")
        let id = try #require(review.launches.first?.sessionID)
        #expect(d.startSessions(review).prompts.count == 1)
        #expect(d.send(.sessionStarted(id, AgentSessionInfo(agentSessionID: "again"))).isEmpty)
    }

    @Test func withheldPromptIsOwedAndResumeSendsItOnce() {
        var d = RunDriver()
        d.approve(threeTasks)
        let session = d.session(of: "T1")
        d.send(.pause(now: true))
        d.send(.promptWithheld(session, .worker(taskID: "T1")))
        #expect(d.run.agentSession(session)?.awaitingReply == false)
        #expect(d.run.agentSession(session)?.heldPrompt == .worker(taskID: "T1"))
        #expect(d.send(.resume).prompts == [.worker(taskID: "T1")])
        #expect(d.send(.resume).prompts.isEmpty)
    }

    @Test func withheldPromptForAnEndedSessionIsIgnored() {
        var d = RunDriver()
        d.approve(threeTasks)
        let session = d.session(of: "T1")
        d.send(.stop)
        #expect(d.send(.promptWithheld(session, .worker(taskID: "T1"))).isEmpty)
    }

    @Test func repairWhilePausedWaitsForResume() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.send(.pause(now: false))
        #expect(d.send(.turnEnded(d.session(of: "T1"), .malformed(.handoff, ["bad"]))).prompts.isEmpty)
        #expect(d.send(.resume).prompts == [.repair(.handoff, problems: ["bad"])])
    }

    // MARK: Item 2: stopped from a reviewer's or re-planner's chat

    @Test func reviewerStoppedFromItsChatHoldsAndResumeReruns() {
        var d = RunDriver()
        d.approve(makePlan(("M1", [makeTask("T1")])))
        d.startSessions(d.finish("T1"))
        d.send(.turnEnded(d.reviewerSession!, .failed(.cancelled)))
        #expect(d.run.hold == .userPaused)
        #expect(d.run.phase == .reviewing(milestoneID: "M1"))
        let resumed = d.send(.resume)
        #expect(resumed.launches.map(\.role) == [.reviewer])
        #expect(d.startSessions(resumed).prompts == [.reviewer(milestoneID: "M1", from: "base", to: "sha-T1")])
        #expect(d.run.reviews.count == 1)
    }

    @Test func replannerStoppedFromItsChatHoldsAndResumeReruns() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.startSessions(d.finish("T1", Handoff(status: .failed)))
        d.send(.turnEnded(d.plannerSession!, .failed(.cancelled)))
        #expect(d.run.hold == .userPaused)
        #expect(d.startSessions(d.send(.resume)).prompts == [.replanner(.taskFailed("T1"))])
        #expect(d.run.counters.replans == 1)
    }

    // MARK: Items 3 and 11: planning never sits with nothing in flight and no hold

    @Test func firstPlannerTurnIsSentAgainAfterARelaunch() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        d.send(.relaunched)
        let resumed = d.send(.resume)
        #expect(resumed.launches.map(\.resumeAgentSessionID) == ["agent-1"])
        #expect(d.startSessions(resumed).prompts == [.planner])
    }

    @Test func pauseNowDuringTheFirstPlannerTurnSendsItAgainOnResume() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        let planner = d.plannerSession!
        #expect(d.send(.pause(now: true)).cancelled == [planner])
        d.send(.turnEnded(planner, .failed(.cancelled)))
        #expect(d.run.hold == .userPaused)
        #expect(d.send(.resume) == [.persist, .sendPrompt(planner, .planner)])
    }

    @Test func plannerThatAlreadyRepliedWaitsForTheUserAfterReopening() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        let planner = d.plannerSession!
        d.send(.turnEnded(planner, .noBlock("Which DB?")))
        d.send(.turnEnded(planner, .failed(.processExited), byUser: true))
        #expect(d.run.hold == .agentUnavailable(role: .planner, message: "The agent process exited."))
        let resumed = d.send(.resume)
        #expect(d.startSessions(resumed).prompts.isEmpty)
        #expect(d.run.hold == .plannerNeedsUser(question: "The planning chat was reopened. Continue the conversation there."))
    }

    @Test func userStoppingARepliedPlannerTurnWaitsForTheUser() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        let planner = d.plannerSession!
        d.send(.turnEnded(planner, .noBlock("Which DB?")))
        d.send(.turnEnded(planner, .failed(.cancelled), byUser: true))
        guard case .plannerNeedsUser = d.run.hold else {
            Issue.record("expected a planner hold, got \(String(describing: d.run.hold))")
            return
        }
    }

    @Test func plannerQuestionWithAClosedUnresumableChatStartsAFreshPlanner() throws {
        var d = RunDriver()
        d.startSessions(d.send(.start), agentIDs: false)
        let planner = d.plannerSession!
        d.send(.turnEnded(planner, .noBlock("Which DB?")))
        d.send(.sessionEnded(planner))
        #expect(d.run.hold == .plannerNeedsUser(question: "Which DB?"))
        let resumed = d.send(.resume)
        let launch = try #require(resumed.launches.first)
        #expect(launch.resumeAgentSessionID == nil)
        #expect(d.startSessions(resumed).prompts == [.planner])
    }

    // MARK: Item 5: blocked chats outside execution

    @Test func relaunchDuringAReplanDoesNotReopenBlockedChats() {
        var d = RunDriver()
        d.approve(threeTasks)
        let blocked = d.session(of: "T1")
        d.send(.turnEnded(blocked, .handoff(Handoff(status: .blocked, blocker: "Key?"))))
        d.send(.requestChanges(""))
        #expect(d.run.phase == .replanning(.taskBlocked("T1")))
        let out = d.send(.relaunched)
        #expect(out.launches.isEmpty)
        #expect(d.send(.blockerAnswered(blocked, passing(d.task("T1")))).isEmpty)
        #expect(d.task("T1").status == .blocked)
    }

    // MARK: Item 7: an old session's time limit

    @Test func timeLimitOfAnOldSessionIsIgnored() {
        var d = RunDriver()
        d.approve(threeTasks)
        let old = d.session(of: "T1")
        d.send(.pause(now: true))
        d.send(.turnEnded(old, .failed(.cancelled)))
        d.startSessions(d.send(.resume))
        #expect(d.session(of: "T1") != old)
        #expect(d.send(.taskTimedOut(session: old)).isEmpty)
        #expect(d.task("T1").status == .running)
    }

    // MARK: Partial work survives a re-plan

    @Test func interruptedWriteTaskResumesInAFreshConversationAfterARevision() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.send(.pause(now: true))
        d.send(.turnEnded(d.session(of: "T1"), .failed(.cancelled)))
        d.startSessions(d.send(.requestChanges("")))
        var revised = threeTasks
        revised.milestones[0].tasks[0].instructions = "Do T1 differently"
        let out = d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: revised))))
        #expect(d.task("T1").status == .running)
        // The old conversation holds the old instructions, so it is not reopened.
        #expect(out.launches.map(\.resumeAgentSessionID) == [nil])
        #expect(d.startSessions(out).prompts == [.resume(taskID: "T1", sameSession: false, startCheckpoint: "base")])
    }

    // MARK: Review cap is re-derived

    @Test func reviewCapComesBackAfterAHarderHold() {
        var d = RunDriver(settings: settings(.handsOff) { $0.reviewRounds = 1 })
        d.approve(makePlan(("M1", [makeTask("T1")]), ("M2", [makeTask("T2")])))
        d.startSessions(d.finish("T1"))
        d.review(ReviewReport(verdict: .changesRequested, findings: [ReviewFinding(id: "F1", title: "Bad")]))
        #expect(d.run.hold == .reviewCapReached(milestoneID: "M1"))
        d.send(.relaunched)
        // Nothing was in flight, so the decision stands, and no new round is started for it.
        #expect(d.run.hold == .reviewCapReached(milestoneID: "M1"))
        #expect(d.run.reviews.count == 1)
    }

    // MARK: Relaunch at rest: no interrupted hold where nothing was cut off

    @Test func newRunWithoutAGoalRelaunchesUntouched() {
        var d = RunDriver(goal: "")
        #expect(d.send(.relaunched).isEmpty)
        #expect(d.run.hold == nil && d.run.phase == .planning)
    }

    @Test func runWithAGoalButNoPlannerYetRelaunchesUntouched() {
        var d = RunDriver()
        #expect(d.send(.relaunched).isEmpty)
        #expect(d.run.hold == nil)
        // Starting it is still possible afterwards.
        #expect(d.send(.start).launches.count == 1)
    }

    @Test func plannerQuestionSurvivesARelaunchWithTheChatReopened() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        d.send(.turnEnded(d.plannerSession!, .noBlock("Which DB?")))
        let out = d.send(.relaunched)
        #expect(out.launches.map(\.resumeAgentSessionID) == ["agent-1"])
        #expect(d.run.hold == .plannerNeedsUser(question: "Which DB?"))
        #expect(d.startSessions(out).prompts.isEmpty)
        #expect(d.run.hold == .plannerNeedsUser(question: "Which DB?"))
    }

    @Test func plannerQuestionWithAnUnresumableChatKeepsTheQuestionAndResumeRestartsIt() {
        var d = RunDriver()
        d.startSessions(d.send(.start), agentIDs: false)
        d.send(.turnEnded(d.plannerSession!, .noBlock("Which DB?")))
        #expect(d.send(.relaunched).launches.isEmpty)
        #expect(d.run.hold == .plannerNeedsUser(question: "Which DB?"))
        #expect(d.startSessions(d.send(.resume)).prompts == [.planner])
    }

    @Test func planningCutOffWhileThePlannerStartedHolds() {
        var d = RunDriver()
        d.send(.start)
        d.send(.relaunched)
        #expect(d.run.hold == .interrupted)
        #expect(d.send(.resume).launches.count == 1)
    }

    @Test func approvalAtRestRelaunchesWithoutAHold() {
        var d = RunDriver()
        d.startSessions(d.send(.start), agentIDs: false)
        d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: threeTasks))))
        #expect(d.send(.relaunched).launches.isEmpty)
        #expect(d.run.hold == nil && d.run.phase == .awaitingPlanApproval)
    }

    @Test(arguments: [RunHold.userPaused, .checkFailed(taskID: "T1")])
    func executingAtRestKeepsItsHold(hold: RunHold) {
        var d = RunDriver(settings: settings(.askEverything))
        d.approve(threeTasks)
        d.finish("T1", Handoff(status: .failed))
        #expect(d.run.hold == .checkFailed(taskID: "T1"))
        if hold == .userPaused {
            d.send(.retry(taskID: "T1"))
            d.send(.pause(now: false))
            d.finish("T1")
        }
        #expect(d.run.hold == hold)
        d.send(.relaunched)
        #expect(d.run.hold == hold)
    }

    @Test func executingBlockedAtRestKeepsTheBlocker() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.send(.turnEnded(d.session(of: "T1"), .handoff(Handoff(status: .blocked, blocker: "Key?"))))
        d.send(.relaunched)
        #expect(d.run.hold == .blocker(taskID: "T1", question: "Key?"))
    }

    @Test func reviewingAtRestKeepsTheReviewCap() {
        var d = RunDriver(settings: settings(.handsOff) { $0.reviewRounds = 1 })
        d.approve(makePlan(("M1", [makeTask("T1")])))
        d.startSessions(d.finish("T1"))
        d.review(ReviewReport(verdict: .changesRequested, findings: [ReviewFinding(id: "F1", title: "Bad")]))
        #expect(d.run.phase == .reviewing(milestoneID: "M1"))
        d.send(.relaunched)
        #expect(d.run.hold == .reviewCapReached(milestoneID: "M1"))
    }

    @Test func finalReviewAtRestKeepsTheReviewCap() {
        var d = RunDriver(settings: settings(.handsOff) { $0.reviewRounds = 1 })
        d.approve(makePlan(("M1", [makeTask("T1")]), ("M2", [makeTask("T2")])))
        d.startSessions(d.finish("T1"))
        d.startSessions(d.review(ReviewReport(verdict: .pass)))
        d.startSessions(d.finish("T2"))
        d.startSessions(d.review(ReviewReport(verdict: .pass)))
        d.review(ReviewReport(verdict: .changesRequested, findings: [ReviewFinding(id: "F1", title: "Bad")]))
        #expect(d.run.phase == .finalReview)
        d.send(.relaunched)
        #expect(d.run.hold == .reviewCapReached(milestoneID: nil))
    }

    @Test func replanningAtRestKeepsThePlannersQuestionAndResumeStartsOver() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.startSessions(d.finish("T1", Handoff(status: .failed)))
        d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: Plan(), needsUser: "Drop T3?"))))
        d.send(.relaunched)
        #expect(d.run.hold == .plannerNeedsUser(question: "Drop T3?"))
        #expect(d.startSessions(d.send(.resume)).prompts == [.replanner(.taskFailed("T1"))])
    }

    @Test func completedRunRelaunchesUntouched() {
        var d = RunDriver()
        d.approve(makePlan(("M1", [makeTask("T1")])))
        d.startSessions(d.finish("T1"))
        d.review(ReviewReport(verdict: .pass))
        #expect(d.run.phase == .completed)
        #expect(d.send(.relaunched).isEmpty)
        #expect(d.run.hold == nil)
    }

    @Test func stoppedRunRelaunchesUntouched() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.send(.stop)
        #expect(d.send(.relaunched).isEmpty)
        #expect(d.run.hold == nil && d.run.phase == .stopped)
    }

    // MARK: Retrying a quiet task, and allowing more past a limit

    @Test func retryingAStalledTaskEndsTheAttemptAsTimedOutAndStartsOver() {
        var d = RunDriver()
        d.approve(threeTasks)
        let session = d.session(of: "T1")
        d.send(.stalled(session))
        #expect(d.run.hold == .stalled(taskID: "T1"))
        let out = d.send(.retry(taskID: "T1"))
        #expect(out.cancelled == [session])
        #expect(out.ended == [session])
        #expect(out.startedTasks == ["T1"])
        #expect(d.run.hold == nil)
        #expect(d.run.attempts(for: "T1").map(\.failure) == [.timedOut, nil])
        // What the quiet agent had changed is still in the worktree, so the next one is told.
        #expect(d.run.attempts(for: "T1").last?.isContinuation == true)
        #expect(d.startSessions(out).prompts == [.resume(taskID: "T1", sameSession: false, startCheckpoint: "base")])
        #expect(d.task("T1").status == .running)
        #expect(d.run.notes.last == RunNote(date: d.run.notes.last?.date ?? .now, message: "Title T1 went quiet, and you retried it.", taskID: "T1"))
    }

    @Test func retryIgnoresARunningTaskThatIsNotTheStalledOne() {
        var d = RunDriver()
        d.approve(readers)
        d.send(.stalled(d.session(of: "R1")))
        #expect(d.send(.retry(taskID: "R2")).isEmpty)
        #expect(d.task("R2").status == .running)
    }

    @Test func allowingMoreSessionsRaisesTheRunsOwnLimit() {
        var d = RunDriver(settings: settings(.handsOff) { $0.sessionsPerRun = 2 })
        d.approve(threeTasks)
        d.finish("T1")
        #expect(d.run.hold == .limit(.sessions))
        let out = d.send(.resume)
        #expect(d.run.settings.limits.sessionsPerRun == 2 + RunLimits().sessionsPerRun)
        #expect(d.run.hold == nil)
        #expect(!out.launches.isEmpty)
        #expect(d.run.notes.last?.message == "You allowed \(RunLimits().sessionsPerRun) more agent sessions.")
    }

    @Test func allowingMorePlanRevisionsRaisesTheRunsOwnLimit() {
        var d = RunDriver(settings: settings(.handsOff) { $0.replansPerRun = 0 })
        d.approve(threeTasks)
        d.finish("T1", Handoff(status: .failed))
        #expect(d.run.hold == .limit(.replans))
        d.send(.resume)
        #expect(d.run.settings.limits.replansPerRun == RunLimits().replansPerRun)
        #expect(d.run.hold == nil)
        #expect(d.run.phase == .replanning(.taskFailed("T1")))
    }
}
