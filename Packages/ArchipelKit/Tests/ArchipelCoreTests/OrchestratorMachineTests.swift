import Foundation
import RemoteFolderKit
import Testing
@testable import ArchipelCore

/// Runs in a worktree on another machine, which can go away at any time.
@MainActor
struct OrchestratorMachineTests {
    let root = RemotePath(machine: UUID(), absolutePath: "/home/me/repo")!.url(isDirectory: true)
    let threeTasks = makePlan(("M1", [makeTask("T1"), makeTask("T2", .readOnly, deps: ["T1"]), makeTask("T3", deps: ["T1"])]))

    private func harness(_ adjust: (inout RunLimits) -> Void = { _ in }) async throws -> EngineHarness {
        let h = try EngineHarness(settings: settings(.handsOff, adjust), root: root)
        h.workspace.machine.continuation.yield(true)
        return h
    }

    private func go(_ isReachable: Bool, _ h: EngineHarness) async throws {
        h.workspace.machine.continuation.yield(isReachable)
        try await h.wait("the engine knows") { h.engine.isWaitingForMachine == !isReachable }
    }

    private func settle() async { for _ in 0..<50 { await Task.yield() } }

    private let long = Duration.seconds(1_000_000)

    /// The machine goes away in every phase in turn, for longer than any limit.
    @Test func anOfflineMachineCostsTheRunNothingInAnyPhase() async throws {
        let h = try await harness()
        defer { h.cleanUp() }
        func outage(_ sleepers: Int, _ what: String) async throws {
            try await h.wait("\(what) has its timers") { h.clock.sleeperCount == sleepers }
            let before = h.run
            try await go(false, h)
            try await h.wait("\(what): no timer runs") { h.clock.sleeperCount == 0 }
            h.clock.advance(by: long)
            await settle()
            #expect(h.run == before, "\(what)")
            #expect(h.run.hold == nil, "\(what)")
            try await go(true, h)
            try await h.wait("\(what): the timers are back") { h.clock.sleeperCount == sleepers }
        }

        let start = AsyncGate()
        h.runtime.startGate = start
        h.engine.submitGoal("Build the thing")
        try await h.wait("the planner starts") { start.waiting == 1 }
        try await outage(1, "a start")
        h.runtime.startGate = nil
        start.open()

        try await h.wait("the planner plans") { h.runtime.waitingTurns.count == 1 }
        try await outage(1, "planning")
        let checkpoint = AsyncGate()
        h.workspace.checkpointGate.withLock { $0 = checkpoint }
        h.runtime.finish(with: planReply(threeTasks))
        try await h.wait("the plan is there") { h.run.phase == .awaitingPlanApproval }
        h.engine.approvePlan()
        try await h.wait("the base is recorded") { checkpoint.waiting == 1 }
        try await outage(1, "a snapshot")
        h.workspace.checkpointGate.withLock { $0 = nil }
        checkpoint.open()

        try await h.wait("T1 is worked on") { h.runtime.waitingTurns.first?.taskID == "T1" }
        try await outage(2, "a worker's turn")
        h.runtime.finish(task: "T1", with: handoffReply("T1"))
        try await h.wait("T2 is worked on") { h.runtime.waitingTurns.contains { $0.taskID == "T2" } }
        h.runtime.finish(task: "T2", with: handoffReply("T2"))
        try await h.wait("T3 is worked on") { h.runtime.waitingTurns.contains { $0.taskID == "T3" } }
        h.runtime.finish(task: "T3", with: handoffReply("T3"))
        try await h.wait("it is reviewed") { h.runtime.waitingTurns.first?.role == .reviewer }
        try await outage(1, "a review")
        h.runtime.finish(with: findingsReply())
        try await h.wait("the run completes") { h.run.phase == .completed }
        #expect(h.run.attempts.allSatisfy { $0.failure == nil } && h.run.attempts.count == 3)
        #expect(h.runtime.requests.count == 5)
    }

    /// Only the time offline is left out. What was used up before is still gone after.
    @Test func theTimeATaskHasGoesOnWhereItWas() async throws {
        let h = try await harness { $0.taskSeconds = 600; $0.stallSeconds = 100_000 }
        defer { h.cleanUp() }
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 runs") { h.clock.deadlines == [.seconds(600), .seconds(100_000)] }
        h.clock.advance(by: .seconds(500))
        try await go(false, h)
        try await h.wait("no timer runs") { h.clock.sleeperCount == 0 }
        h.clock.advance(by: .seconds(5000))
        try await go(true, h)
        try await h.wait("they go on") { h.clock.deadlines == [.seconds(5600), .seconds(105_500)] }
        h.clock.advance(by: .seconds(100))
        try await h.wait("T1 times out") { h.run.attempts(for: "T1").first?.failure == .timedOut }
    }

    /// A quiet agent on a machine that is there is still noticed.
    @Test func aStallAfterAnOutageStillCounts() async throws {
        let h = try await harness { $0.stallSeconds = 60 }
        defer { h.cleanUp() }
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 runs") { h.clock.sleeperCount == 2 }
        try await go(false, h)
        try await go(true, h)
        try await h.wait("the timers are back") { h.clock.sleeperCount == 2 }
        h.clock.advance(by: .seconds(60))
        try await h.wait("the stall holds") { h.run.hold == .stalled(taskID: "T1") }
    }

    /// The snapshot waits for the machine. By the time that is back nobody wants it, and in the mode
    /// that commits it would commit after the user stopped the run.
    @Test func aCheckpointOfAStoppedRunIsNotMade() async throws {
        let h = try await harness()
        defer { h.cleanUp() }
        h.runtime.script = passingScript
        try await h.plan(threeTasks)
        let gate = AsyncGate()
        h.workspace.checkpointGate.withLock { $0 = gate }
        h.engine.approvePlan()
        try await h.wait("the base is recorded") { gate.waiting == 1 }
        try await go(false, h)
        h.engine.stop()
        gate.open()
        try await h.wait("it gives up") { h.log.current.contains("checkpoint 0 not wanted") }
        #expect(!h.log.current.contains("checkpoint 0 Base"))
        #expect(h.run.phase == .stopped)
    }

    @Test(arguments: [true, false]) func aStartThatWaitsForItsMachineEndsWithTheRun(_ isQuitting: Bool) async throws {
        let h = try await harness()
        defer { h.cleanUp() }
        try await go(false, h)
        let gate = AsyncGate()
        h.runtime.startGate = gate
        h.engine.submitGoal("Build the thing")
        try await h.wait("the planner waits") { gate.waiting == 1 }
        if isQuitting { await h.engine.terminate() } else { h.engine.stop() }
        try await h.wait("the start is ended") { h.log.current.contains("end planner -") }
        gate.open()
        await settle()
        #expect(h.runtime.turns.isEmpty)
    }

    // MARK: Paths

    @Test func agentsAreToldTheFolderAsTheirMachineHasIt() async throws {
        let h = try await harness()
        defer { h.cleanUp() }
        h.runtime.script = passingScript
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("the run completes") { h.run.phase == .completed }
        for turn in h.runtime.turns {
            #expect(turn.prompt.contains(turn.role == .planner ? "Repository: /home/me/repo\n" : "Worktree: /home/me/repo\n"))
            #expect(!turn.prompt.contains("archipel-remote") && !turn.prompt.lowercased().contains("sandbox"))
        }
        // The app keeps its own name for it.
        #expect(h.runtime.requests.allSatisfy { $0.workingDirectory == root })
    }

    private func ask(_ kind: PermissionToolKind, _ paths: [String], in session: UUID) -> PermissionAsk {
        PermissionAsk(id: "a", sessionID: session, toolKind: kind, title: "Edit", paths: paths, options: [
            PermissionAskOption(id: "yes", kind: .allowOnce, name: "Allow"), PermissionAskOption(id: "no", kind: .rejectOnce, name: "Reject"),
        ])
    }

    private func working(_ h: EngineHarness) async throws -> UUID {
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 is worked on") { h.runtime.waitingTurns.count == 1 }
        return h.runtime.waitingTurns[0].session
    }

    @Test func theMachineSaysWhereAnEditLeads() async throws {
        let repo = ["data", "me", "repo"]
        for (places, isAllowed) in [
            ([repo, repo + ["a"]], true), ([repo, ["etc", "passwd"]], false), ([repo, nil], false), ([nil, repo + ["a"]], false),
            ([repo, repo], false), ([repo, repo + [".GIT", "config"]], false), ([repo], false), ([], false),
        ] as [([[String]?], Bool)] {
            let h = try await harness()
            defer { h.cleanUp() }
            let session = try await working(h)
            h.workspace.answer.withLock { $0 = places }
            h.runtime.emit(.permissionAsked(ask(.edit, ["/home/me/repo/a"], in: session)))
            try await h.wait("it is decided") { !h.runtime.responses.isEmpty || !h.engine.pendingPermissions.isEmpty }
            #expect(h.runtime.responses.map(\.optionID) == (isAllowed ? ["yes"] : []), "\(places)")
            #expect(h.workspace.asked.current == [["/home/me/repo/a"]])
        }
    }

    @Test func aRequestThatIsGoneBeforeTheMachineAnsweredIsNotShown() async throws {
        let h = try await harness()
        defer { h.cleanUp() }
        let session = try await working(h)
        let gate = AsyncGate()
        h.workspace.placesGate.withLock { $0 = gate }
        h.runtime.emit(.permissionAsked(ask(.edit, ["/home/me/repo/a"], in: session)))
        try await h.wait("the machine is asked") { gate.waiting == 1 }
        h.runtime.emit(.permissionWithdrawn(id: "a", sessionID: session))
        // What doesn't depend on a place needs no machine, and shows that the one before was handled.
        h.runtime.emit(.permissionAsked(PermissionAsk(id: "b", sessionID: session, toolKind: .execute, title: "make", paths: ["/x"], options: [])))
        try await h.wait("the other is shown") { h.engine.pendingPermissions.map(\.ask.id) == ["b"] }
        gate.open()
        await settle()
        #expect(h.engine.pendingPermissions.map(\.ask.id) == ["b"] && h.runtime.responses.isEmpty)
        #expect(h.workspace.asked.current.count == 1)
    }

    /// The same path on this Mac says nothing about the one over there.
    @Test func aPathOfThisMacDecidesNothing() async throws {
        let decoy = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let remote = RemotePath(machine: UUID(), absolutePath: decoy.path)!.url(isDirectory: true)
        #expect(!PermissionPolicy.isInside(decoy.appending(path: "x").path, worktree: remote))
    }

    /// With a clock that goes on, closing the lid during a task would use up one of its attempts.
    @Test func limitsStandStillWhileTheMacSleeps() {
        #expect(RunEngine.defaultClock is SuspendingClock)
    }
}
