import Foundation

/// What the user can do to a draft plan before approving it. Deleting a task also removes every
/// dependency on it. A milestone that loses its last task stays, so tasks can be added back to it;
/// approving the plan leaves it out.
public enum PlanEdits {
    public static func renameTask(_ id: String, to title: String, in plan: inout Plan) {
        updateTask(id, in: &plan) { $0.title = title }
    }

    public static func setInstructions(_ text: String, ofTask id: String, in plan: inout Plan) {
        updateTask(id, in: &plan) { $0.instructions = text }
    }

    public static func setKind(_ kind: TaskKind, ofTask id: String, in plan: inout Plan) {
        updateTask(id, in: &plan) { $0.kind = kind }
    }

    /// Blank lines in an editor are not checks; keeping them would pass the validator's "has checks"
    /// rule while giving the reviewer and the task nothing to verify.
    public static func setChecks(_ checks: [String], ofTask id: String, in plan: inout Plan) {
        let cleaned = checks
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        updateTask(id, in: &plan) { $0.acceptanceChecks = cleaned }
    }

    /// Removes the task and every dependency on it, so the plan stays valid.
    public static func deleteTask(_ id: String, in plan: inout Plan) {
        guard plan.task(id: id) != nil else { return }
        for m in plan.milestones.indices {
            plan.milestones[m].tasks.removeAll { $0.id == id }
            for t in plan.milestones[m].tasks.indices {
                plan.milestones[m].tasks[t].dependsOn.removeAll { $0 == id }
            }
        }
    }

    /// Appends a new task to the milestone and returns its id, which is unique among `usedIDs` and the plan.
    /// Nil when the milestone does not exist.
    @discardableResult
    public static func addTask(toMilestone milestoneID: String, title: String, usedIDs: Set<String>, in plan: inout Plan) -> String? {
        guard let m = plan.milestones.firstIndex(where: { $0.id == milestoneID }) else { return nil }
        let id = freshTaskID(usedIDs: usedIDs.union(plan.allTasks.map(\.id)))
        plan.milestones[m].tasks.append(PlanTask(id: id, title: title, kind: .write, status: .pending, origin: .user))
        return id
    }

    /// SwiftUI `onMove` semantics (`IndexSet` source offsets, destination offset), within one milestone.
    /// Foundation only so the package does not depend on SwiftUI; `moved` matches `move(fromOffsets:toOffset:)`.
    public static func moveTasks(inMilestone milestoneID: String, fromOffsets: IndexSet, toOffset: Int, in plan: inout Plan) {
        guard let m = plan.milestones.firstIndex(where: { $0.id == milestoneID }) else { return }
        plan.milestones[m].tasks = moved(plan.milestones[m].tasks, fromOffsets: fromOffsets, toOffset: toOffset)
    }

    public static func renameMilestone(_ id: String, to title: String, in plan: inout Plan) {
        guard let m = plan.milestones.firstIndex(where: { $0.id == id }) else { return }
        plan.milestones[m].title = title
    }

    /// A task id not in `usedIDs`: the lowest free "T<n>".
    public static func freshTaskID(usedIDs: Set<String>) -> String {
        var n = 1
        while usedIDs.contains("T\(n)") { n += 1 }
        return "T\(n)"
    }

    static func moved<T>(_ items: [T], fromOffsets source: IndexSet, toOffset destination: Int) -> [T] {
        let sources = source.filter { items.indices.contains($0) }
        guard !sources.isEmpty else { return items }
        let destination = min(max(destination, 0), items.count)
        // Rows removed above the destination shift it up; rows at or below it do not.
        let shift = sources.filter { $0 < destination }.count
        var result = items
        let picked = sources.map { items[$0] }
        for index in sources.reversed() { result.remove(at: index) }
        result.insert(contentsOf: picked, at: destination - shift)
        return result
    }

    private static func updateTask(_ id: String, in plan: inout Plan, _ change: (inout PlanTask) -> Void) {
        for m in plan.milestones.indices {
            if let t = plan.milestones[m].tasks.firstIndex(where: { $0.id == id }) {
                change(&plan.milestones[m].tasks[t])
                return
            }
        }
    }
}
