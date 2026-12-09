import Foundation
import Testing
@testable import ArchipelCore

@MainActor
struct OrchestratorEngineTests {
    let threeTasks = makePlan(("M1", [
        makeTask("T1"),
        makeTask("T2", .readOnly, deps: ["T1"]),
        makeTask("T3", deps: ["T1"]),
    ]))

    /// Every session started and every checkpoint taken was saved first, and the file matches the run.
    func expectSavedFirst(_ h: EngineHarness, sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(!h.savedFirst.isEmpty, sourceLocation: sourceLocation)
        #expect(h.savedFirst.allSatisfy { $0 }, sourceLocation: sourceLocation)
        #expect(h.checkpointsSavedFirst.current.allSatisfy { $0 }, sourceLocation: sourceLocation)
        #expect(try h.store.load(h.run.id) == h.run, sourceLocation: sourceLocation)
        #expect(RunInvariants.violations(in: h.run).isEmpty, sourceLocation: sourceLocation)
    }

    @Test func planApproveThreeTasksReviewAndComplete() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        h.runtime.script = passingScript
        try await h.plan(threeTasks)
        #expect(h.run.phase == .awaitingPlanApproval)
        let plannerTurn = try #require(h.runtime.turns.first)
        // The goal is the chat's first message; the role prompt carrying it is what the agent reads.
        #expect(plannerTurn.display == "Build the thing")
        #expect(plannerTurn.prompt.hasPrefix(RolePrompts.marker(for: .planner)))
        #expect(plannerTurn.prompt.contains("Build the thing") && plannerTurn.prompt.contains("Branch: feature"))
        #expect(h.runtime.requests[0].access == .explore)
        #expect(h.runtime.requests[0].model == ModelPreference(model: "test-model"))

        h.engine.approvePlan()
        try await h.wait("the run completes") { h.run.phase == .completed }
        #expect(h.run.plan.allTasks.allSatisfy { $0.status == .done })
        #expect(h.run.baseCheckpoint == "cp0")
        #expect(h.run.attempts(for: "T3").last?.endCheckpoint == "cp2")
        #expect(h.run.reviews.count == 1 && h.run.reviews[0].verdict == .pass)
        #expect(h.run.reviews[0].fromCheckpoint == "cp0" && h.run.reviews[0].toCheckpoint == "cp2")
        #expect(h.log.current.filter { $0.hasPrefix("checkpoint") } == ["checkpoint 0 Base", "checkpoint 1 T1: Title T1", "checkpoint 2 T3: Title T3"])
        #expect(h.runtime.turns.map(\.role) == [.planner, .worker, .worker, .worker, .reviewer])
        #expect(h.runtime.turns[1].display == "Task T1: Title T1")
        #expect(h.run.counters.reportedCost != nil)
        try await h.wait("every session ends") { h.runtime.openSessions.isEmpty }
        #expect(h.changes > 0)
        try expectSavedFirst(h)
    }

    @Test func malformedHandoffIsRepairedInTheSameSession() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        h.runtime.script = { turn in
            if turn.role == .worker, turn.taskID == "T1", turn.number == 1 {
                return TurnResult(outcome: .endTurn, text: "All done, trust me.")
            }
            return passingScript(turn)
        }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 is done") { h.task("T1")?.status == .done }
        let t1 = h.runtime.turns.filter { $0.taskID == "T1" }
        #expect(t1.count == 2)
        #expect(t1[0].session == t1[1].session)
        #expect(t1[1].prompt.contains("could not be used"))
        #expect(t1[1].display == "Asked to fix the reply's format")
        try expectSavedFirst(h)
    }

    @Test func repairCapFailsTheTask() async throws {
        let h = try EngineHarness(settings: settings(.askEverything))
        defer { h.cleanUp() }
        h.runtime.script = { turn in
            turn.role == .worker ? TurnResult(outcome: .endTurn, text: "No block here.") : passingScript(turn)
        }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("the run holds") { h.run.hold != nil }
        #expect(h.run.hold == .checkFailed(taskID: "T1"))
        #expect(h.runtime.turns.filter { $0.taskID == "T1" }.count == 3)
        guard case .malformedOutput = h.run.attempts(for: "T1").last?.failure else {
            Issue.record("expected malformed output")
            return
        }
        try expectSavedFirst(h)
    }

    @Test func transportFailureRetriesOnceInAFreshSession() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        var failed = false
        h.runtime.script = { turn in
            if turn.taskID == "T1", !failed {
                failed = true
                return TurnResult(outcome: .processExited)
            }
            return passingScript(turn)
        }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 is done") { h.task("T1")?.status == .done }
        let starts = h.runtime.requests.filter { $0.taskID == "T1" }
        #expect(starts.count == 2)
        #expect(starts[1].resumeAgentSessionID == nil)
        let retry = try #require(h.runtime.turns.last { $0.taskID == "T1" })
        #expect(retry.prompt.contains("interrupted") && retry.prompt.contains("no memory"))
        #expect(h.run.attempts(for: "T1").map(\.failure) == [.processExited, nil])
        try expectSavedFirst(h)
    }

    @Test func blockedTaskIsAnsweredByTheUserInItsSession() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        h.runtime.script = { turn in
            turn.taskID == "T1" ? handoffReply("T1", status: "blocked", outcome: "fail", blocker: "Which key?") : passingScript(turn)
        }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("the blocker holds") { h.run.hold == .blocker(taskID: "T1", question: "Which key?") }
        let session = try #require(h.run.attempts(for: "T1").last?.sessionID)
        #expect(h.runtime.openSessions.contains(session))

        // The user chatting without a handoff does not end the block.
        h.runtime.emit(.userTurnFinished(sessionID: session, result: TurnResult(outcome: .endTurn, text: "Which key do you mean?")))
        h.runtime.emit(.userTurnFinished(sessionID: session, result: handoffReply("T1")))
        try await h.wait("the run completes") { h.run.phase == .completed }
        #expect(h.run.notes.contains { $0.message.contains("Which key?") })
        try expectSavedFirst(h)
    }

    @Test func failedCheckThenTheUserAccepts() async throws {
        let h = try EngineHarness(settings: settings(.askEverything))
        defer { h.cleanUp() }
        h.runtime.script = { turn in
            turn.taskID == "T1" ? handoffReply("T1", outcome: "fail") : passingScript(turn)
        }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("the check holds") { h.run.hold == .checkFailed(taskID: "T1") }
        h.engine.resume()
        #expect(h.run.hold == .checkFailed(taskID: "T1"))
        h.engine.accept(taskID: "T1")
        try await h.wait("the run completes") { h.run.phase == .completed }
        #expect(h.run.attempts(for: "T1").count == 1)
        try expectSavedFirst(h)
    }

    @Test func milestoneSignOff() async throws {
        let h = try EngineHarness(settings: settings(.milestoneSignOff))
        defer { h.cleanUp() }
        h.runtime.script = passingScript
        try await h.plan(makePlan(("M1", [makeTask("T1")]), ("M2", [makeTask("T2")])))
        h.engine.approvePlan()
        try await h.wait("sign-off holds") { h.run.hold == .signOff(milestoneID: "M1") }
        #expect(h.task("T2")?.status == .pending)
        h.engine.signOff()
        try await h.wait("M2 waits for sign-off") { h.run.hold == .signOff(milestoneID: "M2") }
        h.engine.signOff()
        try await h.wait("the run completes") { h.run.phase == .completed }
        // Two milestones: the whole run gets a final review.
        #expect(h.run.reviews.map(\.milestoneID) == ["M1", "M2", nil])
        try expectSavedFirst(h)
    }

    @Test func replanAfterFailureIsReconciled() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        var firstT1 = true
        let revised = makePlan(("M1", [makeTask("T1"), makeTask("T2", .readOnly, deps: ["T1"])]))
        h.runtime.script = { turn in
            if turn.taskID == "T1", firstT1 {
                firstT1 = false
                return handoffReply("T1", status: "failed", outcome: "fail")
            }
            if turn.role == .planner { return planReply(revised) }
            return passingScript(turn)
        }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("the run completes") { h.run.phase == .completed }
        #expect(h.run.revisions.count == 1)
        #expect(h.run.revisions[0].trigger == .taskFailed("T1"))
        #expect(h.run.revisions[0].droppedTaskIDs == ["T3"])
        #expect(h.task("T3")?.status == .dropped)
        let replanner = try #require(h.runtime.turns.first { $0.role == .planner && $0.number == 1 && $0.session != h.runtime.turns[0].session })
        #expect(replanner.display == "Revising the plan")
        try expectSavedFirst(h)
    }

    @Test func parallelReadersNeverOverlapAWriter() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(makePlan(("M1", [
            makeTask("R1", .readOnly), makeTask("R2", .readOnly), makeTask("W1"), makeTask("R3", .readOnly), makeTask("R4", .readOnly),
        ])))
        h.engine.approvePlan()
        try await h.wait("two readers run") { h.runtime.waitingTurns.count == 2 }
        #expect(Set(h.runtime.waitingTurns.compactMap(\.taskID)) == ["R1", "R2"])
        h.runtime.finish(task: "R2", with: handoffReply("R2"))
        try await h.wait("R2 is done") { h.task("R2")?.status == .done }
        #expect(h.runtime.waitingTurns.compactMap(\.taskID) == ["R1"])
        h.runtime.finish(task: "R1", with: handoffReply("R1"))
        try await h.wait("the writer runs") { h.runtime.waitingTurns.compactMap(\.taskID) == ["W1"] }
        h.runtime.finish(task: "W1", with: handoffReply("W1"))
        try await h.wait("the next readers run") { h.runtime.waitingTurns.count == 2 }
        h.runtime.finish(task: "R3", with: handoffReply("R3"))
        h.runtime.finish(task: "R4", with: handoffReply("R4"))
        try await h.wait("the run completes") { h.run.phase == .completed }
        #expect(h.log.current.overlappingWorkers(writers: ["W1"]).isEmpty)
        let order = h.log.current.filter { $0.hasPrefix("turn worker") || $0.hasPrefix("finish worker") }
        let writerStart = try #require(order.firstIndex(of: "turn worker W1"))
        let writerEnd = try #require(order.firstIndex(of: "finish worker W1"))
        #expect(order[..<writerStart].filter { $0.hasPrefix("finish") }.count == 2)
        #expect(writerEnd == writerStart + 1)
        try expectSavedFirst(h)
    }

    @Test func softPauseLetsTheTurnFinish() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 runs") { h.runtime.waitingTurns.count == 1 }
        h.engine.pause(now: false)
        h.runtime.finish(task: "T1", with: handoffReply("T1"))
        try await h.wait("T1 is done") { h.task("T1")?.status == .done }
        #expect(h.run.hold == .userPaused)
        #expect(h.task("T2")?.status == .pending)
        h.engine.resume()
        try await h.wait("T2 runs") { h.runtime.waitingTurns.compactMap(\.taskID) == ["T2"] }
        try expectSavedFirst(h)
    }

    @Test func pauseNowCancelsAndResumeContinuesTheConversation() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 runs") { h.runtime.waitingTurns.count == 1 }
        h.engine.pause(now: true)
        try await h.wait("T1 is interrupted") { h.task("T1")?.status == .interrupted }
        #expect(h.log.current.contains("cancel worker T1"))
        #expect(h.run.hold == .userPaused)
        let first = try #require(h.runtime.requests.last { $0.taskID == "T1" })
        h.engine.resume()
        try await h.wait("T1 runs again") { h.runtime.waitingTurns.count == 1 }
        let second = try #require(h.runtime.requests.last { $0.taskID == "T1" })
        #expect(second.sessionID != first.sessionID)
        #expect(second.resumeAgentSessionID == "agent-\(h.runtime.requests.firstIndex { $0.sessionID == first.sessionID }! + 1)")
        #expect(h.runtime.waitingTurns[0].prompt.contains("interrupted"))
        #expect(!h.runtime.waitingTurns[0].prompt.contains("no memory"))
        try expectSavedFirst(h)
    }

    @Test func stopMidTaskEndsEverything() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 runs") { h.runtime.waitingTurns.count == 1 }
        h.engine.stop()
        #expect(h.run.phase == .stopped)
        try await h.wait("the session ends") { h.runtime.openSessions.isEmpty && h.runtime.waitingTurns.isEmpty }
        #expect(h.log.current.contains("cancel worker T1"))
        #expect(h.log.current.contains("end worker T1"))
        h.engine.stop()
        h.engine.resume()
        #expect(h.run.phase == .stopped)
        try expectSavedFirst(h)
    }

    @Test(arguments: [true, false])
    func relaunchMidTaskThenResume(agentConfirmed: Bool) async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(threeTasks)
        h.runtime.reportsAgentIDs = agentConfirmed
        h.engine.approvePlan()
        try await h.wait("T1 runs") { h.runtime.waitingTurns.count == 1 }

        let runtime = try await h.relaunch()
        runtime.script = passingScript
        h.engine.relaunched()
        #expect(h.run.hold == .interrupted)
        #expect(h.task("T1")?.status == .interrupted)
        #expect(runtime.requests.isEmpty)

        h.engine.resume()
        try await h.wait("the run completes") { h.run.phase == .completed }
        let restart = try #require(runtime.requests.first)
        #expect(restart.taskID == "T1")
        let prompt = try #require(runtime.turns.first?.prompt)
        #expect(prompt.contains("interrupted"))
        if agentConfirmed {
            #expect(restart.resumeAgentSessionID != nil)
            #expect(!prompt.contains("no memory"))
        } else {
            #expect(restart.resumeAgentSessionID == nil)
            #expect(prompt.contains("no memory"))
        }
        #expect(try h.store.load(h.run.id) == h.run)
    }

    @Test func sessionLimitHolds() async throws {
        let h = try EngineHarness(settings: settings(.handsOff) { $0.sessionsPerRun = 2 })
        defer { h.cleanUp() }
        h.runtime.script = passingScript
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("the limit holds") { h.run.hold == .limit(.sessions) }
        #expect(h.task("T1")?.status == .done)
        #expect(h.runtime.requests.count == 2)
        try expectSavedFirst(h)
    }

    @Test func stallHoldsAndActivityClearsIt() async throws {
        let h = try EngineHarness(settings: settings(.handsOff) {
            $0.stallSeconds = 60
            $0.taskSeconds = 600
        })
        defer { h.cleanUp() }
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 runs with its timers") { h.runtime.waitingTurns.count == 1 && h.clock.sleeperCount == 2 }
        let session = h.runtime.waitingTurns[0].session

        h.clock.advance(by: .seconds(59))
        h.runtime.emit(.activity(sessionID: session))
        try await h.wait("activity rearms the timer") { h.clock.deadlines == [.seconds(119), .seconds(600)] }
        h.clock.advance(by: .seconds(59))
        #expect(h.run.hold == nil)
        h.clock.advance(by: .seconds(1))
        try await h.wait("the stall holds") { h.run.hold == .stalled(taskID: "T1") }
        #expect(!h.log.current.contains("cancel worker T1"))

        h.runtime.emit(.activity(sessionID: session))
        try await h.wait("activity clears the stall") { h.run.hold == nil }
        h.runtime.finish(task: "T1", with: handoffReply("T1"))
        try await h.wait("T1 is done") { h.task("T1")?.status == .done }
        try expectSavedFirst(h)
    }

    @Test func keepWaitingWatchesForTheNextStall() async throws {
        let h = try EngineHarness(settings: settings(.handsOff) {
            $0.stallSeconds = 60
            $0.taskSeconds = 600
        })
        defer { h.cleanUp() }
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 runs with its timers") { h.runtime.waitingTurns.count == 1 && h.clock.sleeperCount == 2 }
        h.clock.advance(by: .seconds(60))
        try await h.wait("the stall holds") { h.run.hold == .stalled(taskID: "T1") }

        h.engine.resume()
        #expect(h.run.hold == nil)
        try await h.wait("the stall timer runs again") { h.clock.deadlines == [.seconds(120), .seconds(600)] }
        h.clock.advance(by: .seconds(60))
        try await h.wait("the stall holds again") { h.run.hold == .stalled(taskID: "T1") }
    }

    @Test func aPromptHeldWhilePausedDoesNotSpendTheTimeBudget() async throws {
        let h = try EngineHarness(settings: settings(.handsOff) { $0.taskSeconds = 600 })
        defer { h.cleanUp() }
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 runs with its timers") { h.runtime.waitingTurns.count == 1 && h.clock.sleeperCount == 2 }
        h.clock.advance(by: .seconds(100))
        h.engine.pause(now: false)
        // A reply without a handoff asks for a repair, which waits for Resume.
        h.runtime.finish(task: "T1", with: TurnResult(outcome: .endTurn, text: "Done, I think."))
        try await h.wait("the repair is held") { h.run.agentSessions.contains { $0.heldPrompt != nil } }
        try await h.wait("no timer runs while paused") { h.clock.sleeperCount == 0 }
        h.clock.advance(by: .seconds(1000))
        #expect(h.run.attempts(for: "T1").last?.failure == nil)

        h.engine.resume()
        try await h.wait("the repair is sent with what was left of the budget") {
            h.runtime.waitingTurns.count == 1 && h.clock.deadlines.contains(.seconds(1100 + 500))
        }
        h.clock.advance(by: .seconds(499))
        #expect(h.run.attempts(for: "T1").last?.failure == nil)
        h.clock.advance(by: .seconds(1))
        try await h.wait("the rest of the budget runs out") { h.run.attempts(for: "T1").first?.failure == .timedOut }
    }

    @Test func openPermissionRequestIsNotAStall() async throws {
        let h = try EngineHarness(settings: settings(.handsOff) { $0.stallSeconds = 60 })
        defer { h.cleanUp() }
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 runs with its timers") { h.runtime.waitingTurns.count == 1 && h.clock.sleeperCount == 2 }
        let session = h.runtime.waitingTurns[0].session
        let ask = PermissionAsk(
            id: "a1", sessionID: session, toolKind: .execute, title: "git push", paths: [],
            options: [PermissionAskOption(id: "yes", kind: .allowOnce, name: "Allow"), PermissionAskOption(id: "no", kind: .rejectOnce, name: "Reject")]
        )
        h.runtime.emit(.permissionAsked(ask))
        try await h.wait("the ask is queued") { h.engine.pendingPermissions.count == 1 }
        #expect(h.engine.pendingPermissions[0].taskID == "T1")
        #expect(h.run.hold == nil)
        h.clock.advance(by: .seconds(120))
        #expect(h.run.hold == nil)
        h.engine.answer(h.engine.pendingPermissions[0].id, optionID: "no")
        try await h.wait("the answer reaches the agent") { h.runtime.responses.count == 1 }
        #expect(h.runtime.responses[0] == ("a1", "no"))
        #expect(h.engine.pendingPermissions.isEmpty)
    }

    @Test func anOpenQuestionIsNotAStallAndGoesWhenAnswered() async throws {
        let h = try EngineHarness(settings: settings(.handsOff) { $0.stallSeconds = 60 })
        defer { h.cleanUp() }
        h.runtime.script = { _ in nil }
        h.engine.submitGoal("Add offline mode")
        try await h.wait("the planner's turn runs with its stall timer") { h.runtime.waitingTurns.count == 1 && h.clock.sleeperCount == 1 }
        let session = h.runtime.waitingTurns[0].session

        h.runtime.emit(.questionAsked(sessionID: session, message: "Which database?"))
        try await h.wait("the question is open") { h.engine.pendingQuestions.count == 1 }
        #expect(h.engine.pendingQuestions[0] == PendingQuestion(sessionID: session, role: .planner, message: "Which database?"))
        h.clock.advance(by: .seconds(120))
        #expect(h.run.hold == nil)

        h.runtime.emit(.questionsSettled(sessionID: session))
        try await h.wait("the question is gone and the stall timer runs again") {
            h.engine.pendingQuestions.isEmpty && h.clock.sleeperCount == 1
        }
        #expect(h.run.hold == nil)
    }

    @Test func safePermissionIsAnsweredAutomatically() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 runs") { h.runtime.waitingTurns.count == 1 }
        let session = h.runtime.waitingTurns[0].session
        let path = h.workspace.root.appendingPathComponent("Sources/a.swift").path
        h.runtime.emit(.permissionAsked(PermissionAsk(
            id: "e1", sessionID: session, toolKind: .edit, title: "Edit a.swift", paths: [path],
            options: [PermissionAskOption(id: "once", kind: .allowOnce, name: "Allow"), PermissionAskOption(id: "never", kind: .rejectOnce, name: "Reject")]
        )))
        try await h.wait("the policy answers") { h.runtime.responses.count == 1 }
        #expect(h.runtime.responses[0] == ("e1", "once"))
        #expect(h.engine.pendingPermissions.isEmpty)
    }

    @Test func hardTimeLimitCancelsAndRetries() async throws {
        let h = try EngineHarness(settings: settings(.handsOff) { $0.taskSeconds = 600 })
        defer { h.cleanUp() }
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 runs with its timers") { h.runtime.waitingTurns.count == 1 && h.clock.sleeperCount == 2 }
        h.clock.advance(by: .seconds(600))
        try await h.wait("T1 is retried") { h.runtime.requests.filter { $0.taskID == "T1" }.count == 2 }
        #expect(h.log.current.contains("cancel worker T1"))
        #expect(h.run.attempts(for: "T1").first?.failure == .timedOut)
        try expectSavedFirst(h)
    }

    @Test func plannerQuestionInPlainTextHoldsForTheUser() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        h.runtime.script = { turn in
            guard turn.role == .planner else { return passingScript(turn) }
            return turn.number == 1 ? TurnResult(outcome: .endTurn, text: "Should it support { nested } input?") : nil
        }
        h.engine.submitGoal("Build the thing")
        try await h.wait("the question holds") { h.run.hold != nil }
        #expect(h.run.hold == .plannerNeedsUser(question: "Should it support { nested } input?"))
        let planner = try #require(h.runtime.requests.first?.sessionID)
        h.runtime.emit(.userTurnFinished(sessionID: planner, result: planReply(threeTasks)))
        try await h.wait("the plan arrives") { h.run.phase == .awaitingPlanApproval }
        #expect(h.run.hold == nil)
    }

    @Test func persistFailureStartsNothing() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("archipel-engine-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocker = directory.appendingPathComponent("runs")
        try Data("not a directory".utf8).write(to: blocker)
        let h = try EngineHarness(storeRoot: blocker, directory: directory)
        defer { h.cleanUp() }
        h.runtime.script = passingScript
        h.engine.submitGoal("Build the thing")
        #expect(h.engine.persistenceError != nil)
        #expect(h.run.agentSessions.count == 1)
        for _ in 0..<20 { await Task.yield() }
        #expect(h.runtime.requests.isEmpty)

        try FileManager.default.removeItem(at: blocker)
        h.engine.retryPersistence()
        #expect(h.engine.persistenceError == nil)
        #expect(h.run.hold == .interrupted)
        #expect(try h.store.load(h.run.id) == h.run)
    }

    @Test func newerFormatIsReadOnly() throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        var run = OrchestratorRun(goal: "g")
        run.formatVersion = OrchestratorRun.currentFormatVersion + 1
        let engine = RunEngine(run: run, runtime: h.runtime, workspace: h.workspace, store: h.store, clock: h.clock)
        #expect(engine.isReadOnly)
        engine.submitGoal("g")
        engine.stop()
        #expect(engine.run == run)
        #expect(throws: RunStore.LoadError.missing) { try h.store.load(run.id) }
    }

    @Test func signInAtSessionStartHolds() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        h.runtime.script = passingScript
        h.runtime.startError = { request in request.taskID == "T1" ? RunRuntimeError.signInRequired("Sign in") : nil }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("the run holds") { h.run.hold != nil }
        #expect(h.run.hold == .agentUnavailable(role: .worker, message: "The agent needs you to sign in."))
        #expect(h.task("T1")?.status == .interrupted)
        h.runtime.startError = { _ in nil }
        h.engine.resume()
        try await h.wait("the run completes") { h.run.phase == .completed }
        try expectSavedFirst(h)
    }
}
