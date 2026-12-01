import Foundation

/// Decides which tasks may start, from the plan alone. Pure: the reducer asks it and acts on the answer.
///
/// Milestones run strictly in order. Inside the current milestone tasks start in plan order: a write
/// task runs alone, read-only tasks may run together, and nothing passes a write task that has not
/// run yet, so a reader never looks at a tree that a writer earlier in the plan is about to change.
public enum RunScheduler {
    /// What execution of the current milestone calls for, ignoring the run's phase and hold.
    public enum Situation: Equatable, Sendable {
        /// These tasks may start now, in this order.
        case start([String])
        /// Tasks are running and nothing more may start beside them.
        case waiting
        /// Tasks are running while others have failed or are blocked; the failures are dealt with
        /// once the running ones finish, so a re-plan never races a task.
        case draining
        /// Nothing is running and these tasks failed or are blocked, in plan order.
        case needsAttention(failed: [String], blocked: [String])
        /// Nothing is running and these unfinished tasks can never become ready, for example because
        /// a dependency was dropped.
        case deadlocked([String])
        /// Every task of the milestone is done or dropped and the milestone has not been reviewed.
        case milestoneFinished(String)
        /// Every milestone is reviewed.
        case planFinished
    }

    /// Task ids to start now. Empty while the run holds or is not executing.
    public static func nextBatch(_ run: OrchestratorRun) -> [String] {
        guard run.hold == nil, run.phase == .executing, run.pendingCheckpoint == nil else { return [] }
        if case .start(let ids) = situation(run) { return ids }
        return []
    }

    /// The first milestone with a task that is not done or dropped, or that is not yet reviewed.
    public static func currentMilestoneIndex(_ plan: Plan) -> Int? {
        plan.milestones.firstIndex { !$0.isReviewed || $0.tasks.contains { !$0.status.isSettled } }
    }

    public static func currentMilestone(_ plan: Plan) -> Milestone? {
        currentMilestoneIndex(plan).map { plan.milestones[$0] }
    }

    public static func isFinished(_ milestone: Milestone) -> Bool {
        milestone.tasks.allSatisfy(\.status.isSettled)
    }

    /// Pending or interrupted, with every dependency done.
    public static func isReady(_ task: PlanTask, in plan: Plan) -> Bool {
        guard task.status == .pending || task.status == .interrupted else { return false }
        return task.dependsOn.allSatisfy { plan.task(id: $0)?.status == .done }
    }

    public static func runningTaskIDs(_ plan: Plan) -> [String] {
        plan.allTasks.filter { $0.status == .running }.map(\.id)
    }

    public static func situation(_ run: OrchestratorRun) -> Situation {
        let plan = run.plan
        guard let index = currentMilestoneIndex(plan) else { return .planFinished }
        let milestone = plan.milestones[index]
        let running = milestone.tasks.filter { $0.status == .running }
        let failed = milestone.tasks.filter { $0.status == .failed }.map(\.id)
        let blocked = milestone.tasks.filter { $0.status == .blocked }.map(\.id)

        if !failed.isEmpty || !blocked.isEmpty {
            return running.isEmpty ? .needsAttention(failed: failed, blocked: blocked) : .draining
        }
        if isFinished(milestone) {
            return running.isEmpty ? .milestoneFinished(milestone.id) : .waiting
        }
        if running.contains(where: { $0.kind == .write }) { return .waiting }

        let capacity = max(run.settings.limits.parallelReaders, 1) - running.count
        var batch: [String] = []
        for task in milestone.tasks where task.status == .pending || task.status == .interrupted {
            let ready = isReady(task, in: plan)
            if task.kind == .write {
                if ready, running.isEmpty, batch.isEmpty { return .start([task.id]) }
                break
            }
            if ready, batch.count < capacity { batch.append(task.id) }
        }
        if !batch.isEmpty { return .start(batch) }
        if !running.isEmpty { return .waiting }
        // The plan-order barrier exists to keep readers off a tree a writer is about to change. A
        // writer that waits on a task listed after it would otherwise stall the milestone for good,
        // so with nothing running the first ready task goes alone, which cannot race anything.
        if let first = milestone.tasks.first(where: { isReady($0, in: plan) }) { return .start([first.id]) }
        let stuck = milestone.tasks.filter { $0.status == .pending || $0.status == .interrupted }.map(\.id)
        return .deadlocked(stuck)
    }
}

extension TaskStatus {
    /// Done or dropped: nothing more will happen to the task.
    public var isSettled: Bool { self == .done || self == .dropped }
}
