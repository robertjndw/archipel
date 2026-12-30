import Foundation

/// What must hold of every run the reducer produces, as sentences. Tests run these after every step;
/// the app may log them, but never repairs a run from them.
public enum RunInvariants {
    public static func violations(in run: OrchestratorRun) -> [String] {
        var problems: [String] = []
        let tasks = run.plan.allTasks

        var ids = Set<String>()
        for task in tasks where !ids.insert(task.id).inserted {
            problems.append("Task id \(task.id) appears twice.")
        }
        var sessionIDs = Set<UUID>()
        for session in run.agentSessions where !sessionIDs.insert(session.id).inserted {
            problems.append("Session \(session.id) appears twice.")
        }
        for attempt in run.attempts where !sessionIDs.contains(attempt.sessionID) {
            problems.append("Attempt \(attempt.number) of \(attempt.taskID) names an unknown session.")
        }

        func openSession(_ id: UUID) -> Bool {
            run.agentSession(id).map { $0.endedAt == nil } ?? false
        }

        for task in tasks {
            let attempts = run.attempts(for: task.id)
            switch task.status {
            case .done where task.kind == .write:
                if !attempts.contains(where: { $0.endCheckpoint != nil }) {
                    problems.append("\(task.id) is done but has no end checkpoint.")
                }
            case .running:
                let awaitingCheckpoint = run.pendingCheckpoint?.taskID == task.id
                let live = attempts.last.map { $0.handoff == nil && $0.failure == nil && openSession($0.sessionID) } ?? false
                if !awaitingCheckpoint && !live {
                    problems.append("\(task.id) is running with neither a live session nor a pending checkpoint.")
                }
            case .blocked:
                if attempts.last?.handoff?.status != .blocked {
                    problems.append("\(task.id) is blocked but its last handoff is not.")
                }
            default:
                break
            }
        }

        let running = tasks.filter { $0.status == .running }
        let writers = running.filter { $0.kind == .write }
        if writers.count > 1 {
            problems.append("More than one write task runs: \(writers.map(\.id).joined(separator: ", ")).")
        }
        if !writers.isEmpty, running.count > writers.count {
            problems.append("Readers run beside the writer \(writers[0].id).")
        }
        if let current = RunScheduler.currentMilestone(run.plan) {
            for task in running where !current.tasks.contains(where: { $0.id == task.id }) {
                problems.append("\(task.id) runs outside the current milestone \(current.id).")
            }
        }

        for session in run.agentSessions where session.endedAt == nil && session.role == .worker {
            let status = session.taskID.flatMap { run.plan.task(id: $0)?.status }
            if status != .running && status != .blocked {
                problems.append("Worker session for \(session.taskID ?? "?") is open while the task is \(status.map(\.rawValue) ?? "missing").")
            }
        }

        for milestone in run.plan.milestones {
            if milestone.isReviewed, !RunScheduler.isFinished(milestone) {
                problems.append("Milestone \(milestone.id) is reviewed with unfinished tasks.")
            }
            if milestone.awaitsSignOff, !milestone.isReviewed {
                problems.append("Milestone \(milestone.id) awaits sign-off before being reviewed.")
            }
        }

        if let pending = run.pendingCheckpoint, let taskID = pending.taskID {
            let status = run.plan.task(id: taskID)?.status
            // A dropped task's leftovers are recorded too, before the review that has to see them.
            if status != .running && status != .interrupted && status != .dropped {
                problems.append("A checkpoint is pending for \(taskID), which is \(status.map(\.rawValue) ?? "missing").")
            }
        }

        switch run.phase {
        case .completed:
            if run.finishedAt == nil { problems.append("The run completed without a finish date.") }
            if !run.plan.milestones.allSatisfy(\.isReviewed) { problems.append("The run completed with a milestone not reviewed.") }
            if run.hold != nil { problems.append("The completed run holds.") }
        case .stopped:
            if !running.isEmpty { problems.append("The stopped run has running tasks.") }
            if run.hold != nil { problems.append("The stopped run holds.") }
        case .reviewing(let milestoneID):
            if !run.plan.milestones.contains(where: { $0.id == milestoneID }) {
                problems.append("Reviewing unknown milestone \(milestoneID).")
            }
            if !running.isEmpty { problems.append("Tasks run during a review.") }
        case .replanning:
            if !running.isEmpty { problems.append("Tasks run during a re-plan.") }
        default:
            break
        }
        if !run.isActive, run.agentSessions.contains(where: { $0.endedAt == nil }) {
            problems.append("A finished run has open sessions.")
        }
        return problems
    }

    /// What one step may never do: undo or rerun finished work, or rewrite history.
    public static func violations(from before: OrchestratorRun, to after: OrchestratorRun) -> [String] {
        var problems: [String] = []
        for task in before.plan.allTasks where task.status == .done {
            guard let now = after.plan.task(id: task.id) else {
                problems.append("Done task \(task.id) disappeared.")
                continue
            }
            if now != task { problems.append("Done task \(task.id) changed.") }
            if after.attempts(for: task.id).count != before.attempts(for: task.id).count {
                problems.append("Done task \(task.id) was started again.")
            }
        }
        // A draft is the user's to cut freely; once a plan executes, ids are history.
        let draft = before.phase == .planning || before.phase == .awaitingPlanApproval
        for task in before.plan.allTasks where !draft && after.plan.task(id: task.id) == nil {
            problems.append("Task \(task.id) was removed instead of dropped.")
        }
        for milestone in before.plan.milestones where milestone.isReviewed {
            guard let now = after.plan.milestones.first(where: { $0.id == milestone.id }) else {
                problems.append("Reviewed milestone \(milestone.id) disappeared.")
                continue
            }
            if now.tasks != milestone.tasks { problems.append("Reviewed milestone \(milestone.id) changed its tasks.") }
            if !now.isReviewed { problems.append("Milestone \(milestone.id) lost its review.") }
        }
        if after.attempts.count < before.attempts.count { problems.append("Attempts were removed.") }
        if after.agentSessions.count < before.agentSessions.count { problems.append("Sessions were removed.") }
        if after.planRevision < before.planRevision { problems.append("The plan revision went back.") }
        if !before.isActive, after.phase != before.phase { problems.append("A finished run changed phase.") }
        return problems
    }
}
