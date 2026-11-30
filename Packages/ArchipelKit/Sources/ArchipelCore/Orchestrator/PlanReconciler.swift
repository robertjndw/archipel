import Foundation

/// Folds a re-planner's revision into the plan being executed without letting it rewrite history.
///
/// The planner sees the whole plan and answers with a whole plan, but only the part that has not
/// happened yet is its to change: done tasks and reviewed milestones stay exactly as they were, and
/// a task it leaves out is dropped rather than deleted, so its id is never handed out again.
public enum PlanReconciler {
    /// Throws `ReplyProblems` worded for the planner, so they can go straight back as a repair prompt.
    ///
    /// - Parameter retiredIDs: Task ids used in the run that may no longer be in `current`, such as
    ///   those named by attempts. Ids in `current` are always treated as used.
    public static func merge(
        current: Plan,
        revised: Plan,
        limits: RunLimits,
        retiredIDs: Set<String> = []
    ) throws -> (plan: Plan, note: (added: [String], dropped: [String], changed: [String])) {
        let running = current.allTasks.filter { $0.status == .running }.map(\.id)
        guard running.isEmpty else {
            throw ReplyProblems(messages: [
                "The plan cannot be revised while \(running.joined(separator: ", ")) \(running.count == 1 ? "is" : "are") still running."
            ])
        }

        var problems: [String] = []
        var currentByID: [String: PlanTask] = [:]
        var currentMilestoneOf: [String: String] = [:]
        for milestone in current.milestones {
            for task in milestone.tasks {
                currentByID[task.id] = task
                currentMilestoneOf[task.id] = milestone.id
            }
        }
        let frozen = current.milestones.filter(\.isReviewed)
        let frozenIDs = Set(frozen.map(\.id))
        let revisedIDs = Set(revised.allTasks.map(\.id))

        // Echoes of what cannot change are ignored; anything new aimed at a reviewed milestone is refused.
        var seen = Set<String>()
        for milestone in revised.milestones {
            for task in milestone.tasks {
                if !seen.insert(task.id).inserted {
                    problems.append("Task id \(task.id) is used more than once.")
                    continue
                }
                let existing = currentByID[task.id]
                if frozenIDs.contains(milestone.id), currentMilestoneOf[task.id] != milestone.id {
                    problems.append("Milestone \(milestone.id) is already reviewed and cannot change. Put \(task.id) in a milestone that has not been reviewed.")
                    continue
                }
                if frozenIDs.contains(milestone.id) || existing?.status == .done { continue }
                if existing?.status == .dropped {
                    problems.append("Task id \(task.id) belongs to a task that was dropped earlier and cannot be reused. Give new work a new id.")
                } else if existing == nil, retiredIDs.contains(task.id) {
                    problems.append("Task id \(task.id) was used earlier in this run and cannot be reused. Give new work a new id.")
                }
            }
        }
        guard problems.isEmpty else { throw ReplyProblems(messages: problems) }

        var added: [String] = []
        var dropped: [String] = []
        var changed: [String] = []

        func isMutable(_ task: PlanTask) -> Bool { !task.status.isSettled }

        /// A current milestone the revision left out keeps its history; whatever had not happened is dropped.
        func omitted(_ milestone: Milestone) -> Milestone {
            var kept = milestone
            kept.awaitsSignOff = false
            kept.tasks = milestone.tasks.compactMap { task in
                guard isMutable(task) else { return task }
                // Moved to another milestone by the revision, so it lives on there.
                if revisedIDs.contains(task.id) { return nil }
                var gone = task
                gone.status = .dropped
                dropped.append(task.id)
                return gone
            }
            return kept
        }

        let currentByMilestone = Dictionary(uniqueKeysWithValues: current.milestones.map { ($0.id, $0) })
        let revisedMilestoneIDs = Set(revised.milestones.map(\.id))
        let unreviewed = current.milestones.filter { !$0.isReviewed }
        let omittedMilestones = unreviewed.filter { !revisedMilestoneIDs.contains($0.id) }

        var milestones = frozen
        milestones += omittedMilestones.filter { $0.tasks.contains { $0.status == .done } }.map(omitted)

        for revisedMilestone in revised.milestones where !frozenIDs.contains(revisedMilestone.id) {
            let base = currentByMilestone[revisedMilestone.id]
            var tasks = base?.tasks.filter { $0.status == .done } ?? []
            for task in revisedMilestone.tasks {
                if let existing = currentByID[task.id] {
                    guard isMutable(existing) else { continue }
                    var updated = task
                    // An interrupted write task may have left part of its work in the tree; staying
                    // interrupted gets its next attempt the resume prompt that says so.
                    updated.status = existing.status == .interrupted && updated.kind == .write ? .interrupted : .pending
                    updated.origin = existing.origin
                    if !sameContent(updated, existing) || existing.status != .pending
                        || currentMilestoneOf[task.id] != revisedMilestone.id {
                        changed.append(task.id)
                    }
                    tasks.append(updated)
                } else {
                    var fresh = task
                    fresh.status = .pending
                    added.append(task.id)
                    tasks.append(fresh)
                }
            }
            for task in base?.tasks ?? [] {
                if task.status == .dropped {
                    tasks.append(task)
                } else if isMutable(task), !revisedIDs.contains(task.id) {
                    var gone = task
                    gone.status = .dropped
                    dropped.append(task.id)
                    tasks.append(gone)
                }
            }
            milestones.append(Milestone(
                id: revisedMilestone.id,
                title: revisedMilestone.title.isEmpty ? (base?.title ?? "") : revisedMilestone.title,
                goal: revisedMilestone.goal.isEmpty ? (base?.goal ?? "") : revisedMilestone.goal,
                tasks: tasks,
                checkpoint: base?.checkpoint,
                isFinalFixes: base?.isFinalFixes ?? false
            ))
        }
        milestones += omittedMilestones.filter { !$0.tasks.contains { $0.status == .done } }.map(omitted)

        let plan = Plan(
            summary: revised.summary.isEmpty ? current.summary : revised.summary,
            context: revised.context.isEmpty ? current.context : revised.context,
            milestones: milestones
        )

        let droppedIDs = Set(plan.allTasks.filter { $0.status == .dropped }.map(\.id))
        for task in plan.allTasks where isMutable(task) {
            for dependency in task.dependsOn where droppedIDs.contains(dependency) {
                problems.append("Task \(task.id) depends on \(dependency), which is dropped. Depend on a live task or remove the dependency.")
            }
        }
        problems += PlanValidator.problems(in: liveView(of: plan), limits: limits)
        guard problems.isEmpty else { throw ReplyProblems(messages: problems) }
        return (plan, (added, dropped, changed))
    }

    /// The plan without dropped tasks or milestones they emptied. Dropped tasks are history: they
    /// count toward no limit, and only other dropped tasks may still depend on them.
    static func liveView(of plan: Plan) -> Plan {
        var live = plan
        let droppedIDs = Set(plan.allTasks.filter { $0.status == .dropped }.map(\.id))
        for index in live.milestones.indices {
            live.milestones[index].tasks.removeAll { $0.status == .dropped }
            // Reported separately, with wording that says the task was dropped rather than unknown.
            for t in live.milestones[index].tasks.indices {
                live.milestones[index].tasks[t].dependsOn.removeAll { droppedIDs.contains($0) }
            }
        }
        live.milestones.removeAll { $0.tasks.isEmpty }
        return live
    }

    private static func sameContent(_ a: PlanTask, _ b: PlanTask) -> Bool {
        a.title == b.title && a.instructions == b.instructions && a.kind == b.kind
            && a.dependsOn == b.dependsOn && a.acceptanceChecks == b.acceptanceChecks
    }
}
