import Foundation
import Testing
@testable import ArchipelCore

/// What the user is told while a run stands still, and that each way it can stand still has a way on.
struct OrchestratorUserDecisionTests {
    let threeTasks = makePlan(("M1", [
        makeTask("T1"),
        makeTask("T2", .readOnly, deps: ["T1"]),
        makeTask("T3", deps: ["T1"]),
    ]))
    let twoMilestones = makePlan(("M1", [makeTask("T1")]), ("M2", [makeTask("T2")]))

    private func row(_ outline: RunOutline, _ id: RunItemID) -> RunItemStatus? {
        outline.allRows.first { $0.id == id }?.status
    }

    // MARK: Answering

    @Test func anAnswerInProgressIsWorkAndNotAQuestion() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.send(.turnEnded(d.session(of: "T1"), .handoff(Handoff(status: .blocked, blocker: "Key?"))))
        let turns: Set = [d.session(of: "T1")]
        #expect(RunAttention.state(of: d.run, pendingPermission: nil) == .waiting(.question, "Title T1 asks: Key?"))
        #expect(row(RunOutline(d.run), .task("T1")) == .needsUser(.question))

        #expect(RunAttention.state(of: d.run, pendingPermission: nil, userTurns: turns) == .working)
        #expect(d.run.openHold(userTurns: turns) == nil)
        #expect(row(RunOutline(d.run, userTurns: turns), .task("T1")) == .working)
        // Someone typing into another chat answers nothing.
        #expect(d.run.openHold(userTurns: [UUID()]) == d.run.hold)
    }

    @Test func anAnswerToTheReplannerIsWorkToo() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.startSessions(d.finish("T1", Handoff(status: .failed)))
        d.send(.turnEnded(d.plannerSession!, .noBlock("Which database?")))
        let turns: Set = [d.plannerSession!]
        #expect(RunAttention.state(of: d.run, pendingPermission: nil, userTurns: turns) == .working)
        #expect(row(RunOutline(d.run), .planner) == .needsUser(.question))
        #expect(row(RunOutline(d.run, userTurns: turns), .planner) == .working)
    }

    @Test func anUnreadableAnswerIsAskedForAgainAndThenTaken() {
        var d = RunDriver()
        d.approve(threeTasks)
        let session = d.session(of: "T1")
        d.send(.turnEnded(session, .handoff(Handoff(status: .blocked, blocker: "Key?"))))
        #expect(d.send(.turnEnded(session, .noBlock("Which one?"), byUser: true)).prompts.isEmpty)
        let out = d.send(.turnEnded(session, .malformed(.handoff, ["no status"]), byUser: true))
        #expect(out.prompts == [.repair(.handoff, problems: ["no status"])])
        // The run still holds, but for the agent now.
        #expect(RunAttention.state(of: d.run, pendingPermission: nil) == .working)
        #expect(d.send(.turnEnded(session, .handoff(passing(d.task("T1"))))).checkpoints == ["T1"])
        #expect(d.run.hold == nil)
    }

    @Test(arguments: [false, true])
    func anAgentThatHangsOnTheRepairLeavesTheQuestionOpen(timesOut: Bool) {
        var d = RunDriver()
        d.approve(threeTasks)
        let session = d.session(of: "T1")
        d.send(.turnEnded(session, .handoff(Handoff(status: .blocked, blocker: "Key?"))))
        // The user's own turn is theirs to stop.
        #expect(d.send(.taskTimedOut(session: session)).cancelled.isEmpty)
        d.send(.turnEnded(session, .malformed(.handoff, ["no status"]), byUser: true))
        #expect(d.run.openHold(userTurns: []) == nil)
        let out = d.send(timesOut ? .taskTimedOut(session: session) : .stalled(session))
        #expect(out.cancelled == [session])
        #expect(d.run.openHold(userTurns: []) == .blocker(taskID: "T1", question: "Key?"))
        d.send(.turnEnded(session, .failed(.cancelled)))
        #expect(d.run.hold == .blocker(taskID: "T1", question: "Key?"))
        #expect(d.send(.retry(taskID: "T1")).startedTasks == ["T1"])
    }

    // MARK: Pausing

    @Test func aPauseIsWorkUntilTheTurnUnderWayEnds() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.send(.pause(now: false))
        #expect(d.run.isPausing)
        #expect(RunAttention.state(of: d.run, pendingPermission: nil) == .working)
        // Not waiting for the turn is still possible.
        #expect(d.send(.pause(now: true)).cancelled == [d.session(of: "T1")])
        d.send(.turnEnded(d.session(of: "T1"), .failed(.cancelled)))
        #expect(!d.run.isPausing)
        #expect(RunAttention.state(of: d.run, pendingPermission: nil) == .idle)
    }

    // MARK: Review cap

    @Test func findingsPastTheCapAreFixedAndReviewedOnceMore() {
        var d = RunDriver(settings: settings(.handsOff) { $0.reviewRounds = 1 })
        d.approve(twoMilestones)
        d.startSessions(d.finish("T1"))
        let bad = ReviewReport(verdict: .changesRequested, findings: [ReviewFinding(id: "F1", title: "Loses data"), ReviewFinding(id: "F2", severity: .nit)])
        d.review(bad)
        #expect(d.run.hold == .reviewCapReached(milestoneID: "M1"))
        let out = d.send(.fixFindings)
        #expect(d.run.hold == nil)
        #expect(out.startedTasks == ["M1-R1-F1"])
        d.startSessions(out)
        d.startSessions(d.finish("M1-R1-F1"))
        #expect(d.run.reviews.last?.round == 2)
        // One round more, not any number of them.
        d.review(bad)
        #expect(d.run.hold == .reviewCapReached(milestoneID: "M1"))
    }

    @Test func findingsOfTheFinalReviewCanBeFixedPastTheCapToo() {
        var d = RunDriver(settings: settings(.handsOff) { $0.reviewRounds = 1 })
        d.approve(twoMilestones)
        d.startSessions(d.finish("T1"))
        d.startSessions(d.review(ReviewReport(verdict: .pass)))
        d.startSessions(d.finish("T2"))
        d.startSessions(d.review(ReviewReport(verdict: .pass)))
        d.review(ReviewReport(verdict: .changesRequested, findings: [ReviewFinding(id: "F1")]))
        #expect(d.run.hold == .reviewCapReached(milestoneID: nil))
        d.startSessions(d.send(.fixFindings))
        d.startSessions(d.finish("final-R1-F1"))
        #expect(d.run.phase == .finalReview && d.run.hold == nil)
    }

    @Test func economyFixesWhatTheFirstReviewFinds() {
        var d = RunDriver(settings: RunSettings(autonomy: .handsOff, effort: .economy))
        d.approve(twoMilestones)
        d.startSessions(d.finish("T1"))
        let out = d.review(ReviewReport(verdict: .changesRequested, findings: [ReviewFinding(id: "F1", severity: .blocker)]))
        #expect(d.run.hold == nil)
        #expect(out.startedTasks == ["M1-R1-F1"])
    }

    // MARK: Trying again

    @Test func aRetriedWriteTaskHearsWhatTheLastAttemptCameTo() {
        var d = RunDriver(settings: settings(.askEverything))
        d.approve(threeTasks)
        d.finish("T1", failingCheck(d.task("T1")))
        d.startSessions(d.send(.retry(taskID: "T1")))
        let prompt = RolePrompts.resume(task: d.task("T1"), run: d.run, sameSession: false, startCheckpoint: "base")
        #expect(prompt.contains("Its changes may still be in the working tree"))
        #expect(prompt.contains("1 failure"))
        #expect(prompt.contains("Did T1"))
    }

    @Test func aRevisionThatKeepsAFailedTaskTellsItsAgentToo() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.startSessions(d.finish("T1", failingCheck(d.task("T1"))))
        let out = d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: threeTasks))))
        #expect(d.startSessions(out).prompts == [.resume(taskID: "T1", sameSession: false, startCheckpoint: "base")])
    }

    // MARK: Asking for changes

    @Test func changesAskedForAtASignOffReachThePlannerAndAreNotHeldUp() {
        var d = RunDriver(settings: settings(.milestoneSignOff))
        d.approve(twoMilestones)
        d.startSessions(d.finish("T1"))
        d.review(ReviewReport(verdict: .pass))
        #expect(d.run.hold == .signOff(milestoneID: "M1"))
        let trigger = ReplanTrigger.changesRequested("Use SQLite")
        #expect(d.startSessions(d.send(.requestChanges("  Use SQLite\n"))).prompts == [.replanner(trigger)])
        let prompt = RolePrompts.replanner(run: d.run, trigger: trigger, worktreePath: "/w", headCheckpoint: nil)
        #expect(prompt.contains("The user said:\n  Use SQLite"))

        let revised = makePlan(("M1", [makeTask("T1")]), ("M2", [makeTask("T9"), makeTask("T2")]))
        let out = d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: revised))))
        #expect(d.run.hold == nil)
        #expect(out.startedTasks == ["T9"])
    }

    @Test func withoutWordsARequestIsAboutTheHeldTask() {
        var d = RunDriver(settings: settings(.askEverything))
        d.approve(threeTasks)
        d.finish("T1", Handoff(status: .failed))
        d.send(.requestChanges(" "))
        #expect(d.run.phase == .replanning(.taskFailed("T1")))
    }

    // MARK: Agents that give out

    @Test func anAgentOutOfItsLimitHoldsTheRunAndLeavesThePlanAlone() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.startSessions(d.send(.turnEnded(d.session(of: "T1"), .failed(.turnFailed("Usage limit reached")))))
        let out = d.send(.turnEnded(d.session(of: "T1"), .failed(.turnFailed("Usage limit reached"))))
        #expect(out.launches.isEmpty)
        #expect(d.run.hold == .agentUnavailable(role: .worker, message: "Usage limit reached"))
        #expect(d.run.phase == .executing)
        #expect(d.run.counters.replans == 0)
        #expect(d.send(.resume).startedTasks == ["T1"])
    }

    @Test func anAgentThatNeverStartsHoldsTheRun() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: threeTasks))))
        d.send(.approvePlan)
        d.send(.checkpointRecorded(taskID: nil, sha: "base"))
        d.send(.sessionStartFailed(d.session(of: "T1"), .timedOut))
        d.send(.sessionStartFailed(d.session(of: "T1"), .timedOut))
        guard case .agentUnavailable(role: .worker, _) = d.run.hold else {
            Issue.record("expected an agent hold, got \(String(describing: d.run.hold))")
            return
        }
    }

    /// An attempt that handed something in shows the agent works, so what came before it is no sign.
    @Test func aCrashAfterAFailedCheckIsRetriedFirst() {
        var d = RunDriver(settings: settings(.askEverything))
        d.approve(threeTasks)
        d.finish("T1", failingCheck(d.task("T1")))
        d.startSessions(d.send(.retry(taskID: "T1")))
        #expect(d.send(.turnEnded(d.session(of: "T1"), .failed(.processExited))).startedTasks == ["T1"])
    }

    @Test(arguments: [RunRole.reviewer, .planner])
    func aQuietReviewerOrPlannerStartsOver(role: RunRole) throws {
        var d = RunDriver()
        if role == .reviewer {
            d.approve(twoMilestones)
            d.startSessions(d.finish("T1"))
        } else {
            d.startSessions(d.send(.start))
        }
        let quiet = try #require(d.run.agentSessions.last?.id)
        d.send(.stalled(quiet))
        #expect(d.run.hold == .stalled(taskID: ""))
        let out = d.send(.startOver)
        #expect(out.cancelled == [quiet] && out.ended == [quiet])
        #expect(out.launches.map(\.role) == [role])
        #expect(out.launches.map(\.resumeAgentSessionID) == [nil])
        #expect(d.startSessions(out).prompts.count == 1)
        #expect(d.run.reviews.count == (role == .reviewer ? 1 : 0))
    }

    // MARK: Leftovers of dropped tasks

    @Test func whatADroppedTaskLeftBehindIsReviewed() {
        var d = RunDriver()
        d.approve(makePlan(("M1", [makeTask("R1", .readOnly), makeTask("T1")])))
        d.startSessions(d.finish("R1"))
        d.startSessions(d.finish("T1", failingCheck(d.task("T1"))))
        let out = d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: makePlan(("M1", [makeTask("R1", .readOnly)]))))))
        #expect(d.task("T1").status == .dropped)
        #expect(out.checkpoints == ["T1"])
        let review = d.send(.checkpointRecorded(taskID: "T1", sha: "sha-T1"))
        #expect(d.task("T1").status == .dropped)
        #expect(d.startSessions(review).prompts == [.reviewer(milestoneID: "M1", from: "base", to: "sha-T1")])
        #expect(d.run.droppedTasksThatRan.map(\.id) == ["T1"])
        d.review(ReviewReport(verdict: .pass))
        #expect(d.run.phase == .completed)
    }

    @Test func leftoversALaterTaskRecordedAreNotRecordedAgain() {
        var d = RunDriver()
        d.approve(makePlan(("M1", [makeTask("T1")])))
        d.startSessions(d.finish("T1", failingCheck(d.task("T1"))))
        d.startSessions(d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: makePlan(("M1", [makeTask("T2")])))))))
        let out = d.finish("T2")
        #expect(out.checkpoints == ["T2"])
        #expect(d.run.phase == .reviewing(milestoneID: "M1"))
    }

    // MARK: The draft

    @Test func approvingLeavesOutAMilestoneWithoutTasks() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: twoMilestones))))
        var plan = d.run.plan
        PlanEdits.deleteTask("T2", in: &plan)
        d.send(.editDraft(plan))
        #expect(d.run.plan.milestones.count == 2)
        d.send(.approvePlan)
        #expect(d.run.phase == .executing)
        #expect(d.run.plan.milestones.map(\.id) == ["M1"])
    }

    @Test func aRefusedDraftNamesItsTasksByTitle() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: twoMilestones))))
        var plan = d.run.plan
        PlanEdits.setChecks([], ofTask: "T2", in: &plan)
        d.send(.editDraft(plan))
        d.send(.approvePlan)
        #expect(d.run.planProblems == ["Title T2 has no acceptance checks. Add at least one runnable command or observable fact."])
    }

    // MARK: Checkpoints

    private func rejectedCommit() -> RunDriver {
        var settings = settings(.handsOff)
        settings.checkpointMode = .commits
        var d = RunDriver(settings: settings)
        d.approve(threeTasks)
        d.send(.turnEnded(d.session(of: "T1"), .handoff(passing(d.task("T1")))))
        d.send(.checkpointFailed(taskID: "T1", message: "lint failed"))
        return d
    }

    @Test func aRejectedCommitCanGoBackToAnAgent() {
        var d = rejectedCommit()
        #expect(d.run.canFixCheckpoint)
        let out = d.send(.fixCheckpoint)
        #expect(out.startedTasks == ["T1"])
        #expect(d.startSessions(out).prompts == [.resume(taskID: "T1", sameSession: false, startCheckpoint: "base")])
        let prompt = RolePrompts.resume(task: d.task("T1"), run: d.run, sameSession: false, startCheckpoint: nil)
        #expect(prompt.contains("lint failed"))
        #expect(d.finish("T1").checkpoints == ["T1"])
        #expect(d.task("T1").status == .done)
        #expect(d.run.counters.commits == 1)
    }

    @Test func aRejectedCommitCanBecomeASnapshot() {
        var d = rejectedCommit()
        let out = d.send(.useSnapshots)
        #expect(d.run.settings.checkpointMode == .snapshots)
        #expect(out.checkpoints == ["T1"])
        d.send(.checkpointRecorded(taskID: "T1", sha: "sha-T1"))
        #expect(d.task("T1").status == .done)
        #expect(d.run.counters.commits == nil)
    }

    @Test func aCommitWithFilesNobodyListedIsNoted() {
        var d = rejectedCommit()
        d.send(.fixCheckpoint)
        var handoff = passing(d.task("T1"))
        handoff.filesTouched = ["./a.swift", "/repo/Sources/b.swift", "Tests/"]
        d.send(.turnEnded(d.session(of: "T1"), .handoff(handoff)))
        d.send(.checkpointRecorded(taskID: "T1", sha: "s", files: ["a.swift", "Sources/b.swift", "Tests/c.swift", "mine.txt"]))
        #expect(d.run.notes.last?.taskID == "T1")
        #expect(d.run.notes.last?.message == "The commit of Title T1 also has changes its agent didn't list: mine.txt.")
    }

    // MARK: Branches

    @Test func anotherBranchHoldsTheCheckpointUntilTheUserSaysWhereToGoOn() {
        var d = RunDriver()
        d.startSessions(d.send(.start))
        d.send(.turnEnded(d.plannerSession!, .plan(PlanProposal(plan: threeTasks))))
        d.send(.approvePlan)
        d.startSessions(d.send(.checkpointRecorded(taskID: nil, sha: "base", branch: "feature")))
        d.send(.turnEnded(d.session(of: "T1"), .handoff(passing(d.task("T1")))))
        d.send(.branchChanged("main"))
        #expect(d.run.hold == .branchChanged(expected: "feature", current: "main"))
        var back = d
        #expect(back.send(.resume).checkpoints == ["T1"])
        #expect(back.run.branch == "feature")
        #expect(d.send(.continueOnBranch).checkpoints == ["T1"])
        #expect(d.run.branch == "main")
    }

    @Test func aRenamedBranchIsStillTheRuns() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.run.branch = "quiet-harbor"
        d.send(.branchRenamed(from: "other", to: "x"))
        #expect(d.run.branch == "quiet-harbor")
        d.send(.branchRenamed(from: "quiet-harbor", to: "fix-login"))
        #expect(d.run.branch == "fix-login")
    }

    /// Git has the new name a moment before the run hears of it, and a checkpoint can fall between.
    @Test func aRenameThatLookedLikeASwitchLiftsTheHold() {
        var d = RunDriver()
        d.approve(threeTasks)
        d.run.branch = "quiet-harbor"
        d.send(.turnEnded(d.session(of: "T1"), .handoff(passing(d.task("T1")))))
        d.send(.branchChanged("fix-login"))
        #expect(d.run.hold == .branchChanged(expected: "quiet-harbor", current: "fix-login"))
        var other = d
        #expect(d.send(.branchRenamed(from: "quiet-harbor", to: "fix-login")).checkpoints == ["T1"])
        #expect(d.run.hold == nil)

        // Renaming the branch it was switched to only changes what the hold calls it.
        #expect(other.send(.branchRenamed(from: "fix-login", to: "main")).checkpoints.isEmpty)
        #expect(other.run.hold == .branchChanged(expected: "quiet-harbor", current: "main"))
    }

    @Test func aPlannersQuestionIsNotLostBehindTheBranchHold() {
        var d = RunDriver(settings: settings(.milestoneSignOff))
        d.approve(twoMilestones)
        d.run.branch = "feature"
        d.startSessions(d.finish("T1"))
        d.review(ReviewReport(verdict: .pass))
        let out = d.send(.requestChanges("Use SQLite"))
        d.send(.branchChanged("main"))
        d.startSessions(out)
        d.send(.turnEnded(d.plannerSession!, .noBlock("Which version?")))
        #expect(d.run.hold == .branchChanged(expected: "feature", current: "main"))
        d.send(.resume)
        #expect(d.run.hold == .plannerNeedsUser(question: ""))
    }

    // MARK: Permissions in the outline

    @Test func onlyTheRowWithARequestNeedsTheUser() {
        var d = RunDriver()
        d.approve(makePlan(("M1", [makeTask("R1", .readOnly), makeTask("R2", .readOnly)])))
        let ask = PermissionAsk(id: "1", sessionID: d.session(of: "R2"), toolKind: .execute, title: "ls", paths: [], options: [])
        let waiting = RunOutline.items(waitingFor: [PendingPermission(ask: ask, role: .worker, taskID: "R2")], in: d.run)
        let outline = RunOutline(d.run, waiting: Set(waiting))
        #expect(row(outline, .task("R1")) == .working)
        #expect(row(outline, .task("R2")) == .needsUser(.permission))
    }
}

@MainActor
struct OrchestratorEngineDecisionTests {
    let plan = makePlan(("M1", [makeTask("T1"), makeTask("T2")]))

    @Test func theUsersTurnShowsWhileItRunsAndABadHandoffIsRepaired() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        h.runtime.script = { turn in
            turn.taskID == "T1" && turn.number == 1 ? handoffReply("T1", status: "blocked", blocker: "Which key?") : passingScript(turn)
        }
        try await h.plan(plan)
        h.engine.approvePlan()
        try await h.wait("the blocker holds") { h.run.hold != nil }
        let session = try #require(h.run.attempts(for: "T1").last?.sessionID)
        h.runtime.emit(.userTurnStarted(sessionID: session))
        try await h.wait("the turn shows") { h.engine.userTurns == [session] }
        h.runtime.emit(.userTurnFinished(sessionID: session, result: TurnResult(outcome: .endTurn, text: "Just asking.")))
        try await h.wait("the turn is over") { h.engine.userTurns.isEmpty }
        #expect(h.runtime.turns.filter { $0.taskID == "T1" }.count == 1)
        h.runtime.emit(.userTurnFinished(sessionID: session, result: TurnResult(outcome: .endTurn, text: "```archipel-handoff\n{\"status\": \"sure\"}\n```")))
        try await h.wait("the run completes") { h.run.phase == .completed }
        #expect(h.runtime.turns.filter { $0.taskID == "T1" }.count == 2)
    }

    @Test func aSwitchedBranchIsNoticedBeforeRecordingAndBeforeGoingOn() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        h.runtime.script = { $0.taskID == "T1" ? nil : passingScript($0) }
        try await h.plan(plan)
        h.engine.approvePlan()
        try await h.wait("T1 is at work") { h.runtime.waitingTurns.contains { $0.taskID == "T1" } }
        #expect(h.run.branch == "feature")
        h.workspace.checkedOut.withLock { $0 = "main" }
        h.runtime.finish(task: "T1", with: handoffReply("T1"))
        let hold = RunHold.branchChanged(expected: "feature", current: "main")
        try await h.wait("the run holds") { h.run.hold == hold }
        #expect(!h.log.current.contains { $0.hasPrefix("checkpoint 1") })

        // Still the wrong one, then no branch at all, then the right one.
        h.workspace.checkedOut.withLock { $0 = nil }
        h.engine.resume()
        try await h.wait("the run holds for a detached HEAD") { h.run.hold == .branchChanged(expected: "feature", current: "") }
        h.workspace.checkedOut.withLock { $0 = "feature" }
        h.engine.resume()
        try await h.wait("the run completes") { h.run.phase == .completed }
    }

    @Test func aRenameWhileACheckpointAsksForTheBranchDoesNotStopTheRun() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        h.runtime.script = { $0.taskID == "T1" ? nil : passingScript($0) }
        try await h.plan(plan)
        h.engine.approvePlan()
        try await h.wait("T1 is at work") { h.runtime.waitingTurns.contains { $0.taskID == "T1" } }
        let gate = AsyncGate()
        h.workspace.branchGate.withLock { $0 = gate }
        h.runtime.finish(task: "T1", with: handoffReply("T1"))
        try await h.wait("the branch is asked for") { gate.waiting == 1 }
        h.workspace.checkedOut.withLock { $0 = "fix" }
        h.engine.branchRenamed(from: "feature", to: "fix")
        h.workspace.branchGate.withLock { $0 = nil }
        gate.open()
        try await h.wait("the run completes") { h.run.phase == .completed }
        #expect(h.run.branch == "fix")
    }

    @Test func aRequestMadeOnAnotherBranchStillReachesThePlanner() async throws {
        let h = try EngineHarness(settings: RunSettings(autonomy: .milestoneSignOff))
        defer { h.cleanUp() }
        h.runtime.script = { passingScript($0) }
        try await h.plan(makePlan(("M1", [makeTask("T1")]), ("M2", [makeTask("T2")])))
        h.engine.approvePlan()
        try await h.wait("the sign-off holds") { h.run.hold == .signOff(milestoneID: "M1") }
        h.workspace.checkedOut.withLock { $0 = "main" }
        h.engine.requestChanges("Use SQLite")
        try await h.wait("the run holds for the branch") { h.run.hold == .branchChanged(expected: "feature", current: "main") }
        #expect(h.run.phase == .replanning(.changesRequested("Use SQLite")))
        h.workspace.checkedOut.withLock { $0 = "feature" }
        h.engine.resume()
        try await h.wait("the hold is gone") { h.run.hold == nil }
        #expect(h.run.phase == .replanning(.changesRequested("Use SQLite")))
    }
}
