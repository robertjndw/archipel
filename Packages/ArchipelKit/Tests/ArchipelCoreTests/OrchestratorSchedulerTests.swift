import Foundation
import Testing
@testable import ArchipelCore

func makeTask(
    _ id: String,
    _ kind: TaskKind = .write,
    deps: [String] = [],
    status: TaskStatus = .pending
) -> PlanTask {
    PlanTask(
        id: id,
        title: "Title \(id)",
        instructions: "Do \(id)",
        kind: kind,
        dependsOn: deps,
        acceptanceChecks: ["check \(id)"],
        status: status
    )
}

func makePlan(_ milestones: (String, [PlanTask])...) -> Plan {
    Plan(summary: "Plan", milestones: milestones.map { Milestone(id: $0.0, title: "Milestone \($0.0)", tasks: $0.1) })
}

func executingRun(_ plan: Plan, parallelReaders: Int = 3) -> OrchestratorRun {
    var limits = RunLimits()
    limits.parallelReaders = parallelReaders
    return OrchestratorRun(
        goal: "g",
        settings: RunSettings(autonomy: .handsOff, limits: limits),
        phase: .executing,
        plan: plan,
        baseCheckpoint: "base",
        createdAt: orchestratorEpoch
    )
}

struct OrchestratorSchedulerTests {
    typealias S = RunScheduler.Situation

    @Test(arguments: [
        // A writer first runs alone.
        ([makeTask("W1"), makeTask("R1", .readOnly)], 3, S.start(["W1"])),
        // Leading readers run together up to the cap.
        ([makeTask("R1", .readOnly), makeTask("R2", .readOnly), makeTask("R3", .readOnly), makeTask("R4", .readOnly), makeTask("W1")], 3, .start(["R1", "R2", "R3"])),
        // Readers stop at the first writer in plan order.
        ([makeTask("R1", .readOnly), makeTask("W1"), makeTask("R2", .readOnly)], 3, .start(["R1"])),
        // Running readers use up the cap.
        ([makeTask("R1", .readOnly, status: .running), makeTask("R2", .readOnly), makeTask("R3", .readOnly), makeTask("R4", .readOnly)], 3, .start(["R2", "R3"])),
        // No writer while readers run, and no reader behind that waiting writer.
        ([makeTask("R1", .readOnly, status: .running), makeTask("W1"), makeTask("R2", .readOnly)], 3, .waiting),
        // Nothing beside a running writer.
        ([makeTask("W1", status: .running), makeTask("R1", .readOnly)], 3, .waiting),
        // A reader waiting on a dependency is skipped; the next ready reader starts.
        ([makeTask("R1", .readOnly), makeTask("R2", .readOnly, deps: ["R1"]), makeTask("R3", .readOnly)], 3, .start(["R1", "R3"])),
        // Interrupted counts as ready.
        ([makeTask("W1", status: .interrupted)], 3, .start(["W1"])),
        // A writer that depends on a task listed after it does not stall the milestone.
        ([makeTask("W1", deps: ["R1"]), makeTask("R1", .readOnly)], 3, .start(["R1"])),
        // Done and dropped tasks are passed over.
        ([makeTask("W1", status: .done), makeTask("W2", status: .dropped), makeTask("W3", deps: ["W1"])], 3, .start(["W3"])),
        // Parallel readers at zero still lets one run.
        ([makeTask("R1", .readOnly), makeTask("R2", .readOnly)], 0, .start(["R1"])),
    ] as [([PlanTask], Int, S)])
    func situationInsideAMilestone(tasks: [PlanTask], readers: Int, expected: S) {
        let run = executingRun(makePlan(("M1", tasks)), parallelReaders: readers)
        #expect(RunScheduler.situation(run) == expected)
    }

    @Test func failuresWaitForRunningTasksToDrain() {
        var run = executingRun(makePlan(("M1", [makeTask("R1", .readOnly, status: .running), makeTask("R2", .readOnly, status: .failed), makeTask("R3", .readOnly)])))
        #expect(RunScheduler.situation(run) == .draining)
        run.plan.milestones[0].tasks[0].status = .done
        #expect(RunScheduler.situation(run) == .needsAttention(failed: ["R2"], blocked: []))
        run.plan.milestones[0].tasks[2].status = .blocked
        #expect(RunScheduler.situation(run) == .needsAttention(failed: ["R2"], blocked: ["R3"]))
    }

    @Test func dependencyOnDroppedTaskDeadlocks() {
        let run = executingRun(makePlan(("M1", [makeTask("W1", status: .dropped), makeTask("W2", deps: ["W1"])])))
        #expect(RunScheduler.situation(run) == .deadlocked(["W2"]))
    }

    @Test func milestonesRunInOrderAndNeedReview() {
        var run = executingRun(makePlan(
            ("M1", [makeTask("W1", status: .done)]),
            ("M2", [makeTask("W2")])
        ))
        #expect(RunScheduler.currentMilestone(run.plan)?.id == "M1")
        #expect(RunScheduler.situation(run) == .milestoneFinished("M1"))
        run.plan.milestones[0].isReviewed = true
        #expect(RunScheduler.situation(run) == .start(["W2"]))
        run.plan.milestones[1].tasks[0].status = .done
        run.plan.milestones[1].isReviewed = true
        #expect(RunScheduler.situation(run) == .planFinished)
        #expect(RunScheduler.currentMilestone(run.plan) == nil)
    }

    @Test func laterMilestoneWaitsEvenWhenReady() {
        let run = executingRun(makePlan(
            ("M1", [makeTask("W1", status: .running)]),
            ("M2", [makeTask("R1", .readOnly)])
        ))
        #expect(RunScheduler.situation(run) == .waiting)
    }

    @Test func nextBatchIsEmptyWhileHeldOrNotExecuting() {
        var run = executingRun(makePlan(("M1", [makeTask("W1")])))
        #expect(RunScheduler.nextBatch(run) == ["W1"])
        run.hold = .userPaused
        #expect(RunScheduler.nextBatch(run).isEmpty)
        run.hold = nil
        run.phase = .reviewing(milestoneID: "M1")
        #expect(RunScheduler.nextBatch(run).isEmpty)
        run.phase = .executing
        run.pendingCheckpoint = PendingCheckpoint(taskID: nil, index: 0, message: "Base")
        #expect(RunScheduler.nextBatch(run).isEmpty)
    }
}
