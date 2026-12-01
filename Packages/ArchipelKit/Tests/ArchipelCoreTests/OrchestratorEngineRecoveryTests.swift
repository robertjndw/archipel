import Foundation
import Testing
@testable import ArchipelCore

/// Engine regression tests: work that must not outlive a pause, a failed save or a quit, and calls
/// that must not hang the run.
@MainActor
struct OrchestratorEngineRecoveryTests {
    let threeTasks = makePlan(("M1", [
        makeTask("T1"),
        makeTask("T2", .readOnly, deps: ["T1"]),
        makeTask("T3", deps: ["T1"]),
    ]))

    func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    // Item 6
    @Test func pauseWhileThePlannerPromptRendersWithholdsIt() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        let gate = AsyncGate()
        h.workspace.branchGate.withLock { $0 = gate }
        h.runtime.script = { turn in turn.role == .planner ? planReply(self.threeTasks) : passingScript(turn) }
        h.engine.submitGoal(h.run.goal)
        try await h.wait("the prompt is rendering") { gate.waiting == 1 }
        h.engine.pause(now: true)
        gate.open()
        let planner = try #require(h.runtime.requests.first?.sessionID)
        try await h.wait("the prompt is owed") { h.run.agentSession(planner)?.heldPrompt == .planner }
        #expect(h.runtime.turns.isEmpty)
        h.engine.resume()
        try await h.wait("the plan arrives") { h.run.phase == .awaitingPlanApproval }
        #expect(h.runtime.turns.count == 1)
    }

    // Item 6
    @Test func stopWhileThePromptRendersSendsNothing() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        let gate = AsyncGate()
        h.workspace.branchGate.withLock { $0 = gate }
        h.engine.submitGoal(h.run.goal)
        try await h.wait("the prompt is rendering") { gate.waiting == 1 }
        h.engine.stop()
        gate.open()
        await settle()
        #expect(h.runtime.turns.isEmpty)
        #expect(h.run.phase == .stopped)
    }

    // Item 7
    @Test func retryPersistenceDropsTimersPermissionsAndOldTimeouts() async throws {
        let h = try EngineHarness(settings: settings(.handsOff) {
            $0.taskSeconds = 600
            $0.stallSeconds = 300
        })
        defer { h.cleanUp() }
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 runs with its timers") { h.runtime.waitingTurns.count == 1 && h.clock.sleeperCount == 2 }
        let session = h.runtime.waitingTurns[0].session
        h.runtime.emit(.permissionAsked(PermissionAsk(
            id: "a1", sessionID: session, toolKind: .execute, title: "make", paths: [],
            options: [PermissionAskOption(id: "yes", kind: .allowOnce, name: "Allow")]
        )))
        try await h.wait("the ask waits") { h.engine.pendingPermissions.count == 1 }

        let directory = h.store.directory(for: h.run.id)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        h.engine.pause(now: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #expect(h.engine.persistenceError != nil)

        h.engine.retryPersistence()
        #expect(h.engine.persistenceError == nil)
        #expect(h.engine.pendingPermissions.isEmpty)
        #expect(h.run.hold == .interrupted)
        try await h.wait("every timer is gone") { h.clock.sleeperCount == 0 }
        let before = h.run
        h.clock.advance(by: .seconds(10_000))
        await settle()
        #expect(h.run == before)
        #expect(try h.store.load(h.run.id) == h.run)
    }

    // Item 9
    @Test func terminateEndsASessionStillStarting() async throws {
        let h = try EngineHarness()
        defer { h.cleanUp() }
        let gate = AsyncGate()
        h.runtime.startGate = gate
        h.engine.submitGoal(h.run.goal)
        try await h.wait("the start is under way") { gate.waiting == 1 }
        await h.engine.terminate()
        #expect(!h.log.current.contains("end planner -"))
        gate.open()
        try await h.wait("the late session is ended") { h.log.current.contains("end planner -") }
        #expect(h.runtime.turns.isEmpty)
    }

    @Test func sessionStartTimeoutFailsTheStartAndEndsTheLateSession() async throws {
        let h = try EngineHarness(settings: settings(.handsOff) { $0.sessionStartSeconds = 30 })
        defer { h.cleanUp() }
        h.runtime.script = passingScript
        try await h.plan(threeTasks)
        let gate = AsyncGate()
        h.runtime.startGate = gate
        h.engine.approvePlan()
        try await h.wait("T1 is starting") { gate.waiting == 1 && h.clock.deadlines.contains(.seconds(30)) }
        h.clock.advance(by: .seconds(30))
        try await h.wait("T1 starts again") { h.runtime.requests.filter { $0.taskID == "T1" }.count == 2 }
        #expect(h.run.attempts(for: "T1").first?.failure == .timedOut)
        gate.open()
        try await h.wait("the run completes") { h.run.phase == .completed }
        try await h.wait("the abandoned session is ended") {
            h.log.current.filter { $0 == "end worker T1" }.count >= 2
        }
        #expect(h.runtime.turns.filter { $0.taskID == "T1" }.count == 1)
    }

    @Test func checkpointTimeoutHoldsAndResumeAsksAgain() async throws {
        let h = try EngineHarness(settings: settings(.handsOff) { $0.checkpointSeconds = 30 })
        defer { h.cleanUp() }
        h.runtime.script = passingScript
        try await h.plan(threeTasks)
        let gate = AsyncGate()
        h.workspace.checkpointGate.withLock { $0 = gate }
        h.engine.approvePlan()
        try await h.wait("the base checkpoint is under way") { gate.waiting == 1 && h.clock.deadlines.contains(.seconds(30)) }
        h.clock.advance(by: .seconds(30))
        try await h.wait("the run holds") { h.run.hold != nil }
        #expect(h.run.hold == .checkpointFailed(taskID: "", message: "Recording the checkpoint took too long."))
        h.engine.resume()
        try await h.wait("the checkpoint is asked again") { gate.waiting == 2 }
        gate.open()
        try await h.wait("the run completes") { h.run.phase == .completed }
        #expect(h.log.current.filter { $0 == "checkpoint 0 Base" }.count == 2)
    }

    @Test func hardTimeLimitDoesNotRunWhileAPermissionWaits() async throws {
        let h = try EngineHarness(settings: settings(.handsOff) {
            $0.taskSeconds = 600
            $0.stallSeconds = 10_000
        })
        defer { h.cleanUp() }
        h.runtime.script = { turn in turn.role == .worker ? nil : passingScript(turn) }
        try await h.plan(threeTasks)
        h.engine.approvePlan()
        try await h.wait("T1 runs with its timers") { h.clock.deadlines == [.seconds(600), .seconds(10_000)] }
        let session = h.runtime.waitingTurns[0].session
        h.clock.advance(by: .seconds(500))
        h.runtime.emit(.permissionAsked(PermissionAsk(
            id: "a1", sessionID: session, toolKind: .execute, title: "make", paths: [],
            options: [PermissionAskOption(id: "yes", kind: .allowOnce, name: "Allow")]
        )))
        try await h.wait("both timers pause") { h.engine.pendingPermissions.count == 1 && h.clock.sleeperCount == 0 }
        h.clock.advance(by: .seconds(300))
        h.engine.answer(h.engine.pendingPermissions[0].id, optionID: "yes")
        // 100 seconds of the budget were left when the question came.
        try await h.wait("the timers rearm") { h.clock.deadlines == [.seconds(900), .seconds(10_800)] }
        h.clock.advance(by: .seconds(99))
        await settle()
        #expect(h.run.attempts(for: "T1").count == 1)
        h.clock.advance(by: .seconds(1))
        try await h.wait("T1 times out") { h.run.attempts(for: "T1").first?.failure == .timedOut }
    }
}
