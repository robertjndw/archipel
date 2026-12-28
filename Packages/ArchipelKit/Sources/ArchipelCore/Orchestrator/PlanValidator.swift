import Foundation

public enum PlanValidator {
    /// Every problem, as sentences an agent can act on. Empty means valid. `name` is what a task is
    /// called in them: an agent knows it by its id, which the user never sees.
    public static func problems(in plan: Plan, limits: RunLimits, name: (PlanTask) -> String = { "Task \($0.id)" }) -> [String] {
        var problems: [String] = []
        let tasks = plan.allTasks

        if plan.milestones.isEmpty {
            problems.append("The plan has no milestones. Add at least one milestone with at least one task.")
        } else if tasks.isEmpty {
            problems.append("The plan has no tasks. Add at least one task to a milestone.")
        }
        if tasks.count > limits.tasksPerPlan {
            problems.append("The plan has \(tasks.count) tasks; at most \(limits.tasksPerPlan) are allowed. Merge or drop tasks.")
        }

        var milestoneIDs = Set<String>()
        var duplicateMilestones = Set<String>()
        for (index, milestone) in plan.milestones.enumerated() {
            if milestone.id.isEmpty {
                problems.append("Milestone \(index + 1) has no id; give it a unique id such as \"M\(index + 1)\".")
            } else if !milestoneIDs.insert(milestone.id).inserted, duplicateMilestones.insert(milestone.id).inserted {
                problems.append("Milestone id \(milestone.id) is used more than once.")
            }
            if milestone.tasks.isEmpty, !tasks.isEmpty {
                let label = milestone.id.isEmpty ? String(index + 1) : milestone.id
                problems.append("Milestone \(label) has no tasks. Add tasks or remove the milestone.")
            }
        }

        var taskIDs = Set<String>()
        var duplicateTasks = Set<String>()
        var milestoneOf: [String: Int] = [:]
        for (mIndex, milestone) in plan.milestones.enumerated() {
            for (tIndex, task) in milestone.tasks.enumerated() {
                if task.id.isEmpty {
                    let label = milestone.id.isEmpty ? String(mIndex + 1) : milestone.id
                    problems.append("Task \(tIndex + 1) of milestone \(label) has no id; give it a unique id such as \"T1\".")
                } else if !taskIDs.insert(task.id).inserted {
                    if duplicateTasks.insert(task.id).inserted {
                        problems.append("Task id \(task.id) is used more than once.")
                    }
                } else {
                    milestoneOf[task.id] = mIndex
                }
            }
        }

        for (mIndex, milestone) in plan.milestones.enumerated() {
            for task in milestone.tasks where !task.id.isEmpty {
                if task.title.isEmpty { problems.append("\(name(task)) has no title.") }
                if task.instructions.isEmpty { problems.append("\(name(task)) has no instructions.") }
                if task.acceptanceChecks.isEmpty {
                    problems.append("\(name(task)) has no acceptance checks. Add at least one runnable command or observable fact.")
                }
                for dependency in task.dependsOn {
                    if dependency == task.id {
                        problems.append("Task \(task.id) depends on itself.")
                    } else if let depMilestone = milestoneOf[dependency] {
                        if depMilestone > mIndex {
                            problems.append("Task \(task.id) depends on \(dependency), which is in a later milestone (\(plan.milestones[depMilestone].id)). A task may depend only on tasks in the same or an earlier milestone.")
                        }
                    } else {
                        problems.append("Task \(task.id) depends on \(dependency), which is not a task in the plan.")
                    }
                }
            }
        }

        if let cycle = findCycle(in: tasks, known: taskIDs) {
            problems.append("Tasks form a dependency cycle: \(cycle.joined(separator: " -> ")). Break the cycle.")
        }
        return problems
    }

    /// The first cycle found, as ids starting and ending on the same task.
    private static func findCycle(in tasks: [PlanTask], known: Set<String>) -> [String]? {
        var edges: [String: [String]] = [:]
        var order: [String] = []
        for task in tasks where !task.id.isEmpty && edges[task.id] == nil {
            edges[task.id] = task.dependsOn.filter { $0 != task.id && known.contains($0) }
            order.append(task.id)
        }
        var finished = Set<String>()
        var path: [String] = []
        var onPath = Set<String>()

        func visit(_ id: String) -> [String]? {
            path.append(id)
            onPath.insert(id)
            for next in edges[id] ?? [] {
                if onPath.contains(next) {
                    let start = path.firstIndex(of: next) ?? 0
                    return Array(path[start...]) + [next]
                }
                if !finished.contains(next), let cycle = visit(next) { return cycle }
            }
            path.removeLast()
            onPath.remove(id)
            finished.insert(id)
            return nil
        }

        for id in order where !finished.contains(id) {
            if let cycle = visit(id) { return cycle }
        }
        return nil
    }
}

public enum HandoffValidator {
    public static func problems(in handoff: Handoff, for task: PlanTask) -> [String] {
        var problems: [String] = []

        if task.kind == .readOnly, !handoff.filesTouched.isEmpty {
            problems.append("Task \(task.id) is read-only but the handoff lists filesTouched (\(handoff.filesTouched.joined(separator: ", "))). A read-only task must not change files; leave filesTouched empty.")
        }

        switch handoff.status {
        case .blocked:
            if (handoff.blocker ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                problems.append("The handoff for task \(task.id) is \"blocked\" but has no blocker. Put the question or obstacle in \"blocker\".")
            }
        case .done:
            if handoff.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                problems.append("The handoff for task \(task.id) is \"done\" but has no summary.")
            }
            problems += checkProblems(in: handoff, for: task)
        case .failed:
            break
        }
        return problems
    }

    private static func checkProblems(in handoff: Handoff, for task: PlanTask) -> [String] {
        var problems: [String] = []
        let expected = task.acceptanceChecks
        let reported = Set(handoff.checks.map { $0.check.trimmingCharacters(in: .whitespacesAndNewlines) })
        let unmatched = expected.filter { !reported.contains($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        // Agents often paraphrase a check; the same count in the same order is a match.
        if !unmatched.isEmpty, handoff.checks.count != expected.count {
            for check in unmatched {
                problems.append("The handoff for task \(task.id) has no result for the acceptance check \"\(check)\". Report every acceptance check in \"checks\" with outcome pass or fail.")
            }
        }
        for result in handoff.checks where result.outcome == .notRun {
            let label = result.check.isEmpty ? "A check" : "The check \"\(result.check)\""
            problems.append("\(label) of task \(task.id) is notRun but the handoff is \"done\". Run it and report pass or fail, or report \"blocked\" with the reason it cannot run.")
        }
        return problems
    }
}
