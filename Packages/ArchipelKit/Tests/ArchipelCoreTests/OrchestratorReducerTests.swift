import Foundation
import Testing
@testable import ArchipelCore

struct OrchestratorReducerTests {
    let threeTasks = makePlan(("M1", [
        makeTask("T1"),
        makeTask("T2", .readOnly, deps: ["T1"]),
        makeTask("T3", deps: ["T1"]),
    ]))

    // MARK: Planning

    @Test func planningStartsAPlannerWhoseFirstPromptCarriesTheGoal() throws {
        var d = RunDriver()
        let started = d.send(.start)
        let launch = try #require(started.launches.first)
        #expect(started == [.persist, .startSession(launch)])
        #expect(launch.role == .planner && launch.access == .explore && launch.resumeAgentSessionID == nil)
        #expect(d.run.counters.sessionsStarted == 1)
        #expect(d.startSessions(started) == [.persist, .sendPrompt(launch.sessionID, .planner)])
        // A second start changes nothing.
        #expect(d.send(.start).isEmpty)
    }

    @Test func emptyGoalDoesNotStartPlanning() {
        var d = RunDriver(goal: "  ")
        #expect(d.send(.start).isEmpty)
        d.send(.goalEdited("Real goal"))
        #expect(d.send(.start).launches.count == 1)
    }

    @Test func plannerQuestionsHoldUntilTheUserAnswersInTheChat() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        let planner = d.plannerSession!
        d.send(.turnEnded(planner, .noBlock("Which database?\n```archipel-plan\n{}\n```")))
        #expect(d.run.hold == .plannerNeedsUser(question: "Which database?"))
        #expect(d.run.phase == .planning)
        // Resume does not answer a question.
        #expect(d.send(.resume).isEmpty)
        d.send(.turnEnded(planner, .plan(PlanProposal(plan: threeTasks)), byUser: true))
        #expect(d.run.hold == nil)
        #expect(d.run.phase == .awaitingPlanApproval)
        #expect(d.run.plan == threeTasks && d.run.proposedPlan == threeTasks)
    }

    @Test func proposalThatNeedsTheUserHolds() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: Plan(), needsUser: "Which platform?"))))
        #expect(d.run.hold == .plannerNeedsUser(question: "Which platform?"))
        #expect(d.run.phase == .planning)
        #expect(d.run.plan.isEmpty)
    }

    @Test func malformedPlansGetRepairPromptsUpToTheCapThenHold() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        let planner = d.plannerSession!
        for _ in 0..<2 {
            let out = d.send(.turnEnded(planner, .malformed(.plan, ["bad"])))
            #expect(out.prompts == [.repair(.plan, problems: ["bad"])])
        }
        let out = d.send(.turnEnded(planner, .malformed(.plan, ["still bad"])))
        #expect(out.prompts.isEmpty)
        guard case .plannerNeedsUser(let question) = d.run.hold else {
            Issue.record("expected a planner hold")
            return
        }
        #expect(question.contains("still bad"))
        // The chat stays open so the user can talk the planner round, and a good reply resets the count.
        d.send(.turnEnded(planner, .plan(PlanProposal(plan: threeTasks)), byUser: true))
        #expect(d.run.phase == .awaitingPlanApproval)
        #expect(d.run.agentSession(planner)?.repairPrompts == 0)
    }

    /// Item 3b: the planner never answered, so the reopened conversation gets the prompt again.
    @Test func plannerFailureHoldsAndResumeReopensTheConversation() throws {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        let planner = d.plannerSession!
        d.send(.turnEnded(planner, .failed(.processExited)))
        #expect(d.run.hold == .agentUnavailable(role: .planner, message: "The agent process exited."))
        let out = d.send(.resume)
        let launch = try #require(out.launches.first)
        #expect(launch.resumeAgentSessionID == "agent-1")
        // The first turn never got its answer, so the prompt goes again.
        #expect(d.startSessions(out).prompts == [.planner])
        #expect(d.run.hold == nil)
    }

    @Test func withoutApprovalAValidProposalStartsExecution() {
        var d = RunDriver(settings: settings(.handsOff, approval: false))
        d.startSessions(d.send(.start))
        let planner = d.plannerSession!
        let out = d.send(.turnEnded(planner, .plan(PlanProposal(plan: threeTasks))))
        #expect(d.run.phase == .executing)
        #expect(out.contains(.endSession(planner)))
        #expect(out.contains(.readBaseCheckpoint))
        #expect(d.run.pendingCheckpoint == PendingCheckpoint(taskID: nil, index: 0, message: "Base"))
    }

    @Test func approvalRejectsAnInvalidPlanAndKeepsThePhase() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: threeTasks))))
        var broken = threeTasks
        broken.milestones[0].tasks[0].acceptanceChecks = []
        d.send(.editDraft(broken))
        d.send(.approvePlan)
        #expect(d.run.phase == .awaitingPlanApproval)
        #expect(d.run.planProblems.contains { $0.contains("T1") })
        d.send(.revertDraft)
        #expect(d.run.planProblems.isEmpty)
        d.send(.approvePlan)
        #expect(d.run.phase == .executing)
    }

    @Test func newerProposalKeepsTheUsersEditsAndSaysSo() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        let planner = d.plannerSession!
        d.send(.turnEnded(planner, .plan(PlanProposal(plan: threeTasks))))
        var edited = threeTasks
        edited.milestones[0].title = "Mine"
        d.send(.editDraft(edited))
        let newer = makePlan(("M1", [makeTask("T1")]))
        d.send(.turnEnded(planner, .plan(PlanProposal(plan: newer)), byUser: true))
        #expect(d.run.plan == edited)
        #expect(d.run.proposedPlan == newer)
        #expect(d.run.newerProposalAvailable)
        d.send(.keepDraftEdits)
        #expect(!d.run.newerProposalAvailable && d.run.plan == edited)
        d.send(.revertDraft)
        #expect(d.run.plan == newer && !d.run.draftEdited)

        // Without edits a newer proposal simply replaces the draft.
        d.send(.turnEnded(planner, .plan(PlanProposal(plan: threeTasks)), byUser: true))
        #expect(d.run.plan == threeTasks && !d.run.newerProposalAvailable)
    }

    // MARK: Execution

    @Test func happyPathRunsTasksCheckpointsReviewsAndCompletes() throws {
        var d = RunDriver()
        let first = d.approve(threeTasks)
        #expect(first.startedTasks == ["T1"])
        #expect(first.launches[0].access == .edit)
        #expect(d.task("T1").status == .running)
        #expect(d.run.plan.milestones[0].checkpoint == MilestoneCheckpoint(base: "base"))
        #expect(d.run.attempts(for: "T1").first?.startCheckpoint == "base")

        // A write task is done only once its checkpoint arrives.
        let handoff = d.send(.turnEnded(d.session(of: "T1"), .handoff(passing(d.task("T1")))))
        #expect(handoff.contains(.recordCheckpoint(taskID: "T1", index: 1, message: "T1: Title T1")))
        #expect(handoff.contains(.endSession(d.session(of: "T1"))))
        #expect(d.task("T1").status == .running)
        let next = d.send(.checkpointRecorded(taskID: "T1", sha: "sha-T1"))
        #expect(d.task("T1").status == .done)
        #expect(d.run.attempts(for: "T1").first?.endCheckpoint == "sha-T1")
        // T2 reads, T3 writes: the reader goes first and alone.
        #expect(next.startedTasks == ["T2"])
        #expect(next.launches[0].access == .readOnly)
        d.startSessions(next)

        // A reader is done at once.
        let afterReader = d.finish("T2")
        #expect(d.task("T2").status == .done)
        #expect(afterReader.checkpoints.isEmpty)
        #expect(afterReader.startedTasks == ["T3"])
        d.startSessions(afterReader)

        let afterLast = d.finish("T3")
        #expect(d.run.phase == .reviewing(milestoneID: "M1"))
        #expect(d.run.plan.milestones[0].checkpoint == MilestoneCheckpoint(base: "base", head: "sha-T3"))
        let reviewer = try #require(afterLast.launches.first)
        #expect(reviewer.role == .reviewer && reviewer.access == .readOnly)
        #expect(d.startSessions(afterLast).prompts == [.reviewer(milestoneID: "M1", from: "base", to: "sha-T3")])

        d.review(ReviewReport(verdict: .pass, findings: [ReviewFinding(id: "F1", severity: .minor, title: "nit")]))
        // One milestone, reviewed, nothing changed since: no final review.
        #expect(d.run.phase == .completed)
        #expect(d.run.finishedAt != nil)
        #expect(d.run.plan.milestones[0].isReviewed)
        #expect(d.run.agentSessions.allSatisfy { $0.endedAt != nil })
    }

    @Test func parallelReadersStartTogetherAndTheWriterWaits() {
        var d = RunDriver()
        let plan = makePlan(("M1", [
            makeTask("R1", .readOnly), makeTask("R2", .readOnly), makeTask("W1"), makeTask("R3", .readOnly),
        ]))
        let first = d.approve(plan)
        #expect(first.startedTasks == ["R1", "R2"])
        #expect(d.finish("R1").startedTasks.isEmpty)
        let afterSecond = d.finish("R2")
        #expect(afterSecond.startedTasks == ["W1"])
    }

    @Test func failingCheckFailsTheTaskAndReplansUnderHandsOff() throws {
        var d = RunDriver()
        d.approve(threeTasks)
        let out = d.finish("T1", failingCheck(d.task("T1")))
        #expect(d.task("T1").status == .failed)
        #expect(out.checkpoints.isEmpty)
        #expect(d.run.phase == .replanning(.taskFailed("T1")))
        #expect(d.run.counters.replans == 1)
        let launch = try #require(out.launches.first)
        #expect(launch.role == .planner)
        #expect(d.startSessions(out).prompts == [.replanner(.taskFailed("T1"))])
    }

    @Test func failureUnderAskEverythingHoldsForTheUser() {
        var d = RunDriver(settings: settings(.askEverything))
        let first = d.approve(threeTasks)
        #expect(first.launches[0].access == .ask)
        d.finish("T1", Handoff(status: .failed, summary: "could not"))
        #expect(d.run.hold == .checkFailed(taskID: "T1"))
        #expect(d.send(.resume).isEmpty)
    }

    @Test func userAcceptsAFailedCheck() {
        var d = RunDriver(settings: settings(.askEverything))
        d.approve(threeTasks)
        d.finish("T1", failingCheck(d.task("T1")))
        let out = d.send(.accept(taskID: "T1"))
        #expect(out.checkpoints == ["T1"])
        #expect(d.run.hold == nil)
        let next = d.send(.checkpointRecorded(taskID: "T1", sha: "sha-T1"))
        #expect(d.task("T1").status == .done)
        #expect(next.startedTasks == ["T2"])
    }

    @Test func userRetriesAFailedTaskInAFreshSession() {
        var d = RunDriver(settings: settings(.askEverything))
        d.approve(threeTasks)
        let firstSession = d.session(of: "T1")
        d.finish("T1", failingCheck(d.task("T1")))
        let out = d.send(.retry(taskID: "T1"))
        #expect(out.startedTasks == ["T1"])
        #expect(d.session(of: "T1") != firstSession)
        // Its edits are still in the worktree, so the new agent is told rather than sent off afresh.
        #expect(d.startSessions(out).prompts == [.resume(taskID: "T1", sameSession: false, startCheckpoint: "base")])
        #expect(d.run.attempts(for: "T1").count == 2)
    }

    @Test func userAddsAFixTaskForAFailedCheck() {
        var d = RunDriver(settings: settings(.askEverything))
        d.approve(threeTasks)
        d.finish("T1", failingCheck(d.task("T1")))
        let out = d.send(.addFixTask(taskID: "T1"))
        #expect(out.checkpoints == ["T1"])
        let fix = d.run.plan.milestones[0].tasks[1]
        #expect(fix.id == "T1-fix")
        #expect(fix.dependsOn == ["T1"])
        #expect(fix.acceptanceChecks == ["check T1"])
        #expect(fix.instructions.contains("make test") && fix.instructions.contains("1 failure"))
        let next = d.send(.checkpointRecorded(taskID: "T1", sha: "sha-T1"))
        #expect(next.startedTasks == ["T1-fix"])
    }

    @Test func blockedTaskHoldsOnceReadersDrainAndTheUsersAnswerFinishesIt() {
        var d = RunDriver()
        let plan = makePlan(("M1", [makeTask("R1", .readOnly), makeTask("R2", .readOnly), makeTask("W1")]))
        d.approve(plan)
        let blocked = Handoff(status: .blocked, summary: "stuck", blocker: "Which API key?")
        let out = d.send(.turnEnded(d.session(of: "R1"), .handoff(blocked)))
        #expect(d.task("R1").status == .blocked)
        // Its session stays open for the answer, and R2 is still running, so no hold yet.
        #expect(!out.ended.contains(d.session(of: "R1")))
        #expect(d.run.hold == nil)
        d.finish("R2")
        #expect(d.run.hold == .blocker(taskID: "R1", question: "Which API key?"))
        #expect(d.send(.resume).isEmpty)

        let answered = d.send(.blockerAnswered(d.session(of: "R1"), passing(d.task("R1"))))
        #expect(d.task("R1").status == .done)
        #expect(d.run.hold == nil)
        #expect(answered.contains(.endSession(d.session(of: "R1"))))
        #expect(answered.startedTasks == ["W1"])
    }

    @Test func blockedTaskNeverReplansByItself() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.send(.turnEnded(d.session(of: "T1"), .handoff(Handoff(status: .blocked, blocker: "?"))))
        #expect(d.run.phase == .executing)
        #expect(d.run.hold == .blocker(taskID: "T1", question: "?"))
        // The user may hand it to the planner instead.
        let out = d.send(.requestChanges(""))
        #expect(d.run.phase == .replanning(.taskBlocked("T1")))
        #expect(out.contains(.endSession(d.session(of: "T1"))))
        #expect(d.run.hold == nil)
    }

    @Test func malformedHandoffsGetRepairsThenFailTheAttempt() {
        var d = RunDriver(settings: settings(.askEverything))
        d.approve(threeTasks)
        let session = d.session(of: "T1")
        for _ in 0..<2 {
            #expect(d.send(.turnEnded(session, .malformed(.handoff, ["no status"]))).prompts == [.repair(.handoff, problems: ["no status"])])
        }
        let out = d.send(.turnEnded(session, .malformed(.handoff, ["no status"])))
        #expect(d.task("T1").status == .failed)
        #expect(d.run.attempts(for: "T1").last?.failure == .malformedOutput("no status"))
        #expect(out.contains(.endSession(session)))
        #expect(d.run.hold == .checkFailed(taskID: "T1"))
    }

    @Test(arguments: [AttemptFailure.maxTokens, .refusal, .timedOut])
    func failedTurnRetriesOnceInAFreshSessionThenFails(failure: AttemptFailure) {
        var d = RunDriver(settings: settings(.askEverything))
        d.approve(threeTasks)
        let first = d.session(of: "T1")
        let retry = d.send(.turnEnded(first, .failed(failure)))
        #expect(retry.startedTasks == ["T1"])
        // A write task may have left part of its work, so the retry gets the resume prompt in a new conversation.
        #expect(retry.launches[0].resumeAgentSessionID == nil)
        #expect(d.startSessions(retry).prompts == [.resume(taskID: "T1", sameSession: false, startCheckpoint: "base")])
        #expect(d.run.attempts(for: "T1").last?.isContinuation == true)

        let second = d.send(.turnEnded(d.session(of: "T1"), .failed(failure)))
        #expect(second.startedTasks.isEmpty)
        #expect(d.task("T1").status == .failed)
        #expect(d.run.hold == .checkFailed(taskID: "T1"))
    }

    @Test func transportRetryOfAReaderIsAFreshStart() {
        var d = RunDriver()
        d.approve(makePlan(("M1", [makeTask("R1", .readOnly)])))
        let retry = d.send(.turnEnded(d.session(of: "R1"), .failed(.processExited)))
        #expect(d.startSessions(retry).prompts == [.worker(taskID: "R1")])
    }

    @Test func signInRequiredHoldsWithoutUsingAnAttempt() {
        var d = RunDriver(settings: settings(.askEverything) { $0.attemptsPerTask = 1 })
        d.approve(threeTasks)
        d.send(.turnEnded(d.session(of: "T1"), .failed(.signInRequired)))
        #expect(d.task("T1").status == .interrupted)
        #expect(d.run.hold == .agentUnavailable(role: .worker, message: "The agent needs you to sign in."))
        let out = d.send(.resume)
        #expect(out.startedTasks == ["T1"])
        #expect(out.launches[0].resumeAgentSessionID == "agent-2")
        #expect(d.startSessions(out).prompts == [.resume(taskID: "T1", sameSession: true, startCheckpoint: "base")])
        // With one attempt allowed, a failure now fails it: the sign-in did not count.
        d.send(.turnEnded(d.session(of: "T1"), .failed(.maxTokens)))
        #expect(d.task("T1").status == .failed)
    }

    @Test func sessionStartFailureCountsAsATransportFailure() {
        var d = RunDriver(settings: settings(.askEverything))
        d.startSessions(d.send(.start))
        d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: threeTasks))))
        d.send(.approvePlan)
        let started = d.send(.checkpointRecorded(taskID: nil, sha: "base"))
        let id = started.launches[0].sessionID
        let retry = d.send(.sessionStartFailed(id, .processExited))
        #expect(d.run.agentSession(id)?.endedAt != nil)
        #expect(retry.startedTasks == ["T1"])
    }

    @Test func cancelledByTheUserInterruptsAndPauses() {
        var d = RunDriver()
        d.approve(threeTasks)
        let out = d.send(.turnEnded(d.session(of: "T1"), .failed(.cancelled)))
        #expect(d.task("T1").status == .interrupted)
        #expect(d.run.hold == .userPaused)
        #expect(out.startedTasks.isEmpty)
    }

    @Test func softPauseLetsRunningTurnsFinishAndStartsNothing() {
        var d = RunDriver()
        d.approve(threeTasks)
        #expect(d.send(.pause(now: false)) == [.persist])
        let out = d.finish("T1")
        #expect(d.task("T1").status == .done)
        #expect(out.startedTasks.isEmpty)
        #expect(d.run.hold == .userPaused)
        let resumed = d.send(.resume)
        #expect(resumed.startedTasks == ["T2"])
    }

    @Test func pauseNowCancelsRunningTurnsAndResumeContinuesTheSameConversation() {
        var d = RunDriver()
        d.approve(threeTasks)
        let session = d.session(of: "T1")
        let out = d.send(.pause(now: true))
        #expect(out == [.persist, .cancelTurn(session)])
        d.send(.turnEnded(session, .failed(.cancelled)))
        #expect(d.task("T1").status == .interrupted)
        #expect(d.run.attempts(for: "T1").last?.failure == .cancelled)
        let resumed = d.send(.resume)
        #expect(resumed.launches.map(\.resumeAgentSessionID) == ["agent-2"])
        #expect(d.startSessions(resumed).prompts == [.resume(taskID: "T1", sameSession: true, startCheckpoint: "base")])
    }

    @Test func stopEndsEverythingAndIsIdempotent() {
        var d = RunDriver()
        d.approve(makePlan(("M1", [makeTask("R1", .readOnly), makeTask("R2", .readOnly)])))
        let sessions = [d.session(of: "R1"), d.session(of: "R2")]
        let out = d.send(.stop)
        #expect(out.cancelled == sessions)
        #expect(out.ended == sessions)
        #expect(d.run.phase == .stopped)
        #expect(d.task("R1").status == .interrupted)
        #expect(d.send(.stop).isEmpty)
        #expect(d.send(.resume).isEmpty)
        // A late reply changes nothing.
        #expect(d.send(.turnEnded(sessions[0], .handoff(passing(d.task("R1"))))).isEmpty)
    }

    @Test func sessionLimitHolds() {
        var d = RunDriver(settings: settings(.handsOff) { $0.sessionsPerRun = 2 })
        d.approve(threeTasks)
        #expect(d.run.counters.sessionsStarted == 2)
        let out = d.finish("T1")
        #expect(out.startedTasks.isEmpty)
        #expect(d.run.hold == .limit(.sessions))
        // Resuming allows the run another default-sized allowance of sessions.
        #expect(d.send(.resume).startedTasks == ["T2"])
        #expect(d.run.settings.limits.sessionsPerRun == 2 + RunLimits().sessionsPerRun)
    }

    @Test func stallHoldsWithoutKillingAndClearsWithActivity() {
        var d = RunDriver()
        d.approve(threeTasks)
        let session = d.session(of: "T1")
        let out = d.send(.stalled(session))
        #expect(out == [.persist])
        #expect(d.run.hold == .stalled(taskID: "T1"))
        d.send(.activityResumed(session))
        #expect(d.run.hold == nil)
        d.send(.stalled(session))
        // The stalled turn finishing also clears it.
        d.finish("T1")
        #expect(d.run.hold == nil)
        #expect(d.task("T2").status == .running)
    }

    @Test func hardTimeLimitCancelsAndFailsTheAttempt() {
        var d = RunDriver()
        d.approve(threeTasks)
        let session = d.session(of: "T1")
        let out = d.send(.taskTimedOut(session: session))
        #expect(out.cancelled == [session])
        #expect(out.ended.contains(session))
        #expect(d.run.attempts(for: "T1").first?.failure == .timedOut)
        #expect(out.startedTasks == ["T1"])
        // The cancelled turn's own result arrives late and is ignored.
        #expect(d.send(.turnEnded(session, .failed(.cancelled))).isEmpty)
    }

    @Test func checkpointFailureHoldsAndResumeAsksAgain() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.send(.turnEnded(d.session(of: "T1"), .handoff(passing(d.task("T1")))))
        d.send(.checkpointFailed(taskID: "T1", message: "disk full"))
        #expect(d.run.hold == .checkpointFailed(taskID: "T1", message: "disk full"))
        let out = d.send(.resume)
        #expect(out.checkpoints == ["T1"])
        d.send(.checkpointRecorded(taskID: "T1", sha: "sha-T1"))
        #expect(d.task("T1").status == .done)
    }

    // MARK: Reviews

    @Test func majorFindingsBecomeFixTasksAndTheNextRoundRuns() throws {
        var d = RunDriver()
        d.approve(makePlan(("M1", [makeTask("T1")])))
        d.startSessions(d.finish("T1"))
        let findings = [
            ReviewFinding(id: "F1", severity: .major, title: "Leak", detail: "Leaks a handle", file: "a.swift", line: 3, verify: "No leak in Instruments"),
            ReviewFinding(id: "F2", severity: .minor, title: "Name"),
            ReviewFinding(id: "F3", severity: .blocker, title: "Crash"),
        ]
        let out = d.review(ReviewReport(verdict: .changesRequested, summary: "fix", findings: findings))
        #expect(d.run.phase == .executing)
        let tasks = d.run.plan.milestones[0].tasks
        #expect(tasks.map(\.id) == ["T1", "M1-R1-F1", "M1-R1-F2"])
        #expect(tasks[1].origin == .fix(round: 1, findingIDs: ["F1"]))
        #expect(tasks[1].acceptanceChecks == ["No leak in Instruments"])
        #expect(tasks[1].instructions.contains("a.swift:3") && tasks[1].instructions.contains("Leaks a handle"))
        #expect(tasks[2].origin == .fix(round: 1, findingIDs: ["F3"]))
        #expect(d.run.reviews[0].findings.map(\.fixTaskID) == ["M1-R1-F1", nil, "M1-R1-F2"])
        #expect(out.startedTasks == ["M1-R1-F1"])
        d.startSessions(out)
        d.startSessions(d.finish("M1-R1-F1"))
        let second = d.finish("M1-R1-F2")
        #expect(d.run.phase == .reviewing(milestoneID: "M1"))
        #expect(d.startSessions(second).prompts == [.reviewer(milestoneID: "M1", from: "base", to: "sha-M1-R1-F2")])
        #expect(d.run.reviews.last?.round == 2)
        d.review(ReviewReport(verdict: .pass))
        #expect(d.run.plan.milestones[0].isReviewed)
    }

    @Test func reviewCapHoldsAndResumeAcceptsTheMilestone() {
        var d = RunDriver(settings: settings(.handsOff) { $0.reviewRounds = 1 })
        d.approve(makePlan(("M1", [makeTask("T1")]), ("M2", [makeTask("T2")])))
        d.startSessions(d.finish("T1"))
        d.review(ReviewReport(verdict: .changesRequested, findings: [ReviewFinding(id: "F1", title: "Bad")]))
        #expect(d.run.hold == .reviewCapReached(milestoneID: "M1"))
        #expect(d.run.plan.milestones[0].tasks.count == 1)
        let out = d.send(.resume)
        #expect(d.run.plan.milestones[0].isReviewed)
        #expect(out.startedTasks == ["T2"])
    }

    @Test func milestoneWithoutCodeChangesIsReviewedWithoutASession() {
        var d = RunDriver()
        d.approve(makePlan(("M1", [makeTask("R1", .readOnly)]), ("M2", [makeTask("T1")])))
        let out = d.finish("R1")
        #expect(d.run.plan.milestones[0].isReviewed)
        #expect(out.launches.map(\.role) == [.worker])
        #expect(out.startedTasks == ["T1"])
    }

    @Test func milestoneSignOffHoldsUntilTheUserSignsOff() {
        var d = RunDriver(settings: settings(.milestoneSignOff))
        d.approve(makePlan(("M1", [makeTask("T1")]), ("M2", [makeTask("T2")])))
        d.startSessions(d.finish("T1"))
        d.review(ReviewReport(verdict: .pass))
        #expect(d.run.hold == .signOff(milestoneID: "M1"))
        #expect(d.send(.resume).isEmpty)
        let out = d.send(.signOff)
        #expect(d.run.hold == nil)
        #expect(out.startedTasks == ["T2"])
    }

    @Test func deviationsReplanAfterTheMilestoneAndAQuietMilestoneDoesNot() {
        var quiet = RunDriver()
        quiet.approve(makePlan(("M1", [makeTask("T1")]), ("M2", [makeTask("T2")])))
        quiet.startSessions(quiet.finish("T1"))
        quiet.review(ReviewReport(verdict: .pass))
        #expect(quiet.run.phase == .executing)
        #expect(quiet.run.counters.replans == 0)

        var d = RunDriver()
        d.approve(makePlan(("M1", [makeTask("T1")]), ("M2", [makeTask("T2")])))
        d.startSessions(d.finish("T1", passing(d.task("T1"), deviations: ["Used SQLite instead"])))
        d.review(ReviewReport(verdict: .pass))
        #expect(d.run.phase == .replanning(.milestoneFinished("M1")))
    }

    @Test func noMilestoneReplanWhenNothingRemains() {
        var d = RunDriver()
        d.approve(makePlan(("M1", [makeTask("T1")])))
        d.startSessions(d.finish("T1", passing(d.task("T1"), concerns: ["Slow"])))
        d.review(ReviewReport(verdict: .pass))
        #expect(d.run.phase == .completed)
    }

    @Test func finalReviewFindingsGoToATrailingMilestone() throws {
        var d = RunDriver()
        d.approve(makePlan(("M1", [makeTask("T1")]), ("M2", [makeTask("T2")])))
        d.startSessions(d.finish("T1"))
        d.startSessions(d.review(ReviewReport(verdict: .pass)))
        let toFinal = d.finish("T2")
        d.startSessions(toFinal)
        let final = d.startSessions(d.review(ReviewReport(verdict: .pass)))
        #expect(d.run.phase == .finalReview)
        #expect(final.prompts == [.reviewer(milestoneID: nil, from: "base", to: "sha-T2")])
        #expect(d.run.reviews.last?.milestoneID == nil)
        #expect(d.run.reviews.last?.fromCheckpoint == "base")
        #expect(d.run.reviews.last?.toCheckpoint == "sha-T2")

        let out = d.review(ReviewReport(verdict: .changesRequested, findings: [ReviewFinding(id: "F1", title: "Missing docs")]))
        let trailing = try #require(d.run.plan.milestones.last)
        #expect(trailing.isFinalFixes && trailing.id == "final-fixes-1")
        #expect(trailing.tasks.map(\.id) == ["final-R1-F1"])
        #expect(out.startedTasks == ["final-R1-F1"])
        d.startSessions(out)
        let again = d.finish("final-R1-F1")
        #expect(d.run.phase == .finalReview)
        #expect(d.run.plan.milestones.last?.isReviewed == true)
        #expect(d.startSessions(again).prompts == [.reviewer(milestoneID: nil, from: "base", to: "sha-final-R1-F1")])
        d.review(ReviewReport(verdict: .pass))
        #expect(d.run.phase == .completed)
    }

    // MARK: Re-planning

    @Test func revisionIsMergedRecordedAndExecutionContinues() {
        var d = RunDriver()
        d.approve(threeTasks)
        let replan = d.finish("T1", failingCheck(d.task("T1")))
        d.startSessions(replan)
        let planner = d.plannerSession!
        let revised = makePlan(("M1", [makeTask("T1"), makeTask("T4", .readOnly)]))
        let out = d.send(.turnEnded(planner, .plan(PlanProposal(plan: revised, rationale: "simpler"))))
        #expect(d.run.phase == .executing)
        #expect(d.run.planRevision == 1)
        let note = d.run.revisions.last
        #expect(note?.trigger == .taskFailed("T1"))
        #expect(note?.rationale == "simpler")
        #expect(note?.addedTaskIDs == ["T4"])
        #expect(note?.droppedTaskIDs.sorted() == ["T2", "T3"])
        #expect(note?.changedTaskIDs == ["T1"])
        #expect(out.contains(.endSession(planner)))
        #expect(out.startedTasks == ["T1"])
    }

    @Test func reconciliationProblemsGoBackAsRepairPrompts() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.startSessions(d.finish("T1", failingCheck(d.task("T1"))))
        let planner = d.plannerSession!
        let out = d.send(.turnEnded(planner, .plan(PlanProposal(plan: makePlan(("M1", [makeTask("T1", deps: ["T9"])]))))))
        guard case .repair(.plan, let problems) = out.prompts.first else {
            Issue.record("expected a repair prompt")
            return
        }
        #expect(problems.contains { $0.contains("T9") })
        #expect(d.run.phase == .replanning(.taskFailed("T1")))
    }

    @Test func replansWithoutProgressHoldAndResumeResetsTheStreak() {
        var d = RunDriver(settings: settings(.handsOff) { $0.replansWithoutProgress = 1 })
        d.approve(threeTasks)
        d.startSessions(d.finish("T1", Handoff(status: .failed, summary: "no")))
        d.startSessions(d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: threeTasks)))))
        #expect(d.run.phase == .executing)
        d.finish("T1", Handoff(status: .failed, summary: "no again"))
        #expect(d.run.hold == .limit(.replansWithoutProgress))
        d.startSessions(d.send(.resume))
        #expect(d.run.phase == .replanning(.taskFailed("T1")))
        #expect(d.run.counters.replansSinceProgress == 1)
    }

    @Test func repeatedFailedCheckHoldsWithItsOwnChoices() {
        var d = RunDriver(settings: settings(.handsOff) { $0.replansWithoutProgress = 1 })
        d.approve(threeTasks)
        d.startSessions(d.finish("T1", failingCheck(d.task("T1"))))
        d.startSessions(d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: threeTasks)))))
        d.finish("T1", failingCheck(d.task("T1")))
        #expect(d.run.hold == .checkFailed(taskID: "T1"))
    }

    @Test func replansPerRunHolds() {
        var d = RunDriver(settings: settings(.handsOff) { $0.replansPerRun = 0 })
        d.approve(threeTasks)
        d.finish("T1", Handoff(status: .failed))
        #expect(d.run.hold == .limit(.replans))
        #expect(d.run.phase == .executing)
    }

    @Test func progressResetsTheReplanStreak() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.startSessions(d.finish("T1", Handoff(status: .failed)))
        #expect(d.run.counters.replansSinceProgress == 1)
        d.startSessions(d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: threeTasks)))))
        d.finish("T1")
        #expect(d.run.counters.replansSinceProgress == 0)
    }

    @Test func replannerQuestionHoldsAndResumeStartsItOver() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.startSessions(d.finish("T1", Handoff(status: .failed)))
        let first = d.plannerSession!
        d.send(.turnEnded(first, .plan(PlanProposal(plan: Plan(), needsUser: "Drop T3?"))))
        #expect(d.run.hold == .plannerNeedsUser(question: "Drop T3?"))
        let out = d.send(.resume)
        #expect(out.ended == [first])
        #expect(d.startSessions(out).prompts == [.replanner(.taskFailed("T1"))])
        // Started over, but still one re-plan.
        #expect(d.run.counters.replans == 1)
    }

    @Test func userAsksThePlannerToReviseOnlyWithNothingRunning() {
        var d = RunDriver()
        d.approve(threeTasks)
        #expect(d.send(.requestChanges("")).isEmpty)
        d.finish("T1")
        d.send(.pause(now: false))
        d.finish("T2")
        let out = d.send(.requestChanges(""))
        #expect(d.run.phase == .replanning(.userRequested))
        #expect(out.launches.map(\.role) == [.planner])
    }

    @Test func deadlockAsksThePlanner() {
        var run = executingRun(makePlan(("M1", [makeTask("T1", status: .dropped), makeTask("T2", deps: ["T1"])])))
        run.settings.autonomy = .handsOff
        var d = RunDriver(run)
        d.send(.resume)
        #expect(d.run.phase == .replanning(.taskBlocked("T2")))
    }

    // MARK: Relaunch

    @Test func relaunchMidTaskHoldsAndResumeReopensTheConversation() {
        var d = RunDriver()
        d.approve(threeTasks)
        let out = d.send(.relaunched)
        #expect(out == [.persist])
        #expect(d.task("T1").status == .interrupted)
        #expect(d.run.hold == .interrupted)
        #expect(d.run.agentSessions.allSatisfy { $0.endedAt != nil })
        let resumed = d.send(.resume)
        #expect(resumed.launches.map(\.resumeAgentSessionID) == ["agent-2"])
        #expect(d.startSessions(resumed).prompts == [.resume(taskID: "T1", sameSession: true, startCheckpoint: "base")])
    }

    @Test func relaunchBeforeTheAgentConfirmedASessionResumesFresh() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: threeTasks))))
        d.send(.approvePlan)
        let started = d.send(.checkpointRecorded(taskID: nil, sha: "base"))
        d.startSessions(started, agentIDs: false)
        d.send(.relaunched)
        let resumed = d.send(.resume)
        #expect(resumed.launches.map(\.resumeAgentSessionID) == [nil])
        #expect(d.startSessions(resumed).prompts == [.resume(taskID: "T1", sameSession: false, startCheckpoint: "base")])
    }

    @Test func relaunchedReadersRerunFresh() {
        var d = RunDriver()
        d.approve(makePlan(("M1", [makeTask("R1", .readOnly)])))
        d.send(.relaunched)
        #expect(d.startSessions(d.send(.resume)).prompts == [.worker(taskID: "R1")])
    }

    @Test func relaunchAwaitingACheckpointAsksForItAgain() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.send(.turnEnded(d.session(of: "T1"), .handoff(passing(d.task("T1")))))
        d.send(.relaunched)
        #expect(d.task("T1").status == .interrupted)
        let out = d.send(.resume)
        #expect(out.checkpoints == ["T1"])
        #expect(out.launches.isEmpty)
        d.send(.checkpointRecorded(taskID: "T1", sha: "sha-T1"))
        #expect(d.task("T1").status == .done)
        #expect(d.run.attempts(for: "T1").count == 1)
    }

    @Test func relaunchWhileIdleInPlanningReopensTheChatWithoutAHold() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        d.send(.turnEnded(d.plannerSession!, .noBlock("Which DB?")))
        let out = d.send(.relaunched)
        #expect(out.launches.map(\.resumeAgentSessionID) == ["agent-1"])
        #expect(d.run.hold == .plannerNeedsUser(question: "Which DB?"))
        #expect(d.startSessions(out).prompts.isEmpty)
    }

    @Test func relaunchDuringAPlannerTurnHolds() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        let out = d.send(.relaunched)
        #expect(out.launches.isEmpty)
        #expect(d.run.hold == .interrupted)
        #expect(d.run.phase == .planning)
        let resumed = d.send(.resume)
        #expect(resumed.launches.map(\.resumeAgentSessionID) == ["agent-1"])
    }

    @Test func relaunchDuringApprovalKeepsThePhaseWithoutAHold() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: threeTasks))))
        let out = d.send(.relaunched)
        #expect(d.run.phase == .awaitingPlanApproval)
        #expect(d.run.hold == nil)
        #expect(out.launches.count == 1)
    }

    @Test func relaunchDuringReviewOrReplanRerunsFresh() {
        var d = RunDriver()
        d.approve(makePlan(("M1", [makeTask("T1")])))
        d.startSessions(d.finish("T1"))
        d.send(.relaunched)
        #expect(d.run.hold == .interrupted)
        let review = d.send(.resume)
        #expect(d.startSessions(review).prompts == [.reviewer(milestoneID: "M1", from: "base", to: "sha-T1")])
        #expect(d.run.reviews.count == 1)
        #expect(d.run.reviews[0].sessionID == review.launches[0].sessionID)

        var r = RunDriver()
        r.approve(threeTasks)
        r.startSessions(r.finish("T1", Handoff(status: .failed)))
        r.send(.relaunched)
        #expect(r.run.hold == .interrupted)
        #expect(r.startSessions(r.send(.resume)).prompts == [.replanner(.taskFailed("T1"))])
        #expect(r.run.counters.replans == 1)
    }

    @Test func relaunchKeepsASignOffHold() {
        var d = RunDriver(settings: settings(.milestoneSignOff))
        d.approve(makePlan(("M1", [makeTask("T1")]), ("M2", [makeTask("T2")])))
        d.startSessions(d.finish("T1"))
        d.review(ReviewReport(verdict: .pass))
        d.send(.relaunched)
        #expect(d.run.hold == .signOff(milestoneID: "M1"))
    }

    @Test func relaunchReopensABlockedChat() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.send(.turnEnded(d.session(of: "T1"), .handoff(Handoff(status: .blocked, blocker: "Key?"))))
        let old = d.session(of: "T1")
        let out = d.send(.relaunched)
        #expect(out.launches.map(\.resumeAgentSessionID) == ["agent-2"])
        #expect(d.session(of: "T1") != old)
        #expect(d.startSessions(out).prompts.isEmpty)
        d.send(.blockerAnswered(d.session(of: "T1"), passing(d.task("T1"))))
        #expect(d.run.pendingCheckpoint?.taskID == "T1")
    }

    @Test func nothingRestartsOnItsOwnAfterRelaunch() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.send(.relaunched)
        for event in [RunEvent.start, .approvePlan, .signOff, .settingsChanged(d.run.settings)] {
            #expect(d.send(event).launches.isEmpty)
        }
    }

    // MARK: Misc

    @Test func staleRepliesAreIgnored() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.finish("T1")
        let old = d.run.attempts(for: "T1")[0].sessionID
        #expect(d.send(.turnEnded(old, .handoff(passing(d.task("T1"))))).isEmpty)
        #expect(d.send(.turnEnded(UUID(), .failed(.processExited))).isEmpty)
    }

    @Test func costsAddUp() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.send(.turnEnded(d.session(of: "T1"), .handoff(passing(d.task("T1"))), cost: TurnCost(amount: 0.5, currency: "USD")))
        d.send(.turnEnded(UUID(), .noBlock(""), cost: TurnCost(amount: 0.25, currency: "USD")))
        #expect(d.run.counters.reportedCost == 0.75)
        #expect(d.run.counters.costCurrency == "USD")
    }

    @Test func settingsAndTitlesChangeWithoutMovingTheRun() {
        var d = RunDriver()
        d.approve(threeTasks)
        let out = d.send(.settingsChanged(settings(.askEverything)))
        #expect(out == [.persist])
        #expect(d.run.settings.autonomy == .askEverything)
        d.send(.renamed("Mine"))
        #expect(d.run.displayTitle == "Mine")
    }

    @Test func lostSessionFailsItsTurn() {
        var d = RunDriver(settings: settings(.askEverything) { $0.attemptsPerTask = 1 })
        d.approve(threeTasks)
        d.send(.sessionEnded(d.session(of: "T1")))
        #expect(d.task("T1").status == .interrupted)
        #expect(d.run.hold == .agentUnavailable(role: .worker, message: "The agent process exited."))
        #expect(d.run.attempts(for: "T1")[0].failure == .processExited)
    }

    @Test func agentSessionIDConfirmedLaterIsUsedOnResume() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: threeTasks))))
        d.send(.approvePlan)
        d.startSessions(d.send(.checkpointRecorded(taskID: nil, sha: "base")), agentIDs: false)
        d.send(.agentSessionIDConfirmed(d.session(of: "T1"), "late-id"))
        d.send(.pause(now: true))
        d.send(.turnEnded(d.session(of: "T1"), .failed(.cancelled)))
        #expect(d.send(.resume).launches.map(\.resumeAgentSessionID) == ["late-id"])
    }
}
