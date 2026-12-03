import Foundation

/// Identity of a row in the Orchestrator list. Tasks and reviews are keyed by what they are rather than
/// by position, so a selection survives a re-plan that reorders or inserts rows.
public enum RunItemID: Hashable, Sendable {
    case planner
    case task(String)
    /// A nil milestone is the final review.
    case review(milestoneID: String?, round: Int)
    case revision(Int)
    case summary
}

public enum RunItemStatus: Sendable, Equatable {
    case queued, working, needsUser, done, failed, blocked, interrupted
}

/// What the Orchestrator tab's list shows, derived from a run so a `List` can render it directly.
public struct RunOutline: Equatable, Sendable {
    public struct Row: Identifiable, Equatable, Sendable {
        public var id: RunItemID
        public var title: String
        /// Nil for rows without a state, such as a revision.
        public var status: RunItemStatus?
        /// An SF Symbol for rows that are not tasks.
        public var symbolName: String?
        /// Short trailing text such as "fix", "read-only", "3 findings", "+2 -1".
        public var detail: String?

        public init(id: RunItemID, title: String, status: RunItemStatus? = nil, symbolName: String? = nil, detail: String? = nil) {
            self.id = id
            self.title = title
            self.status = status
            self.symbolName = symbolName
            self.detail = detail
        }
    }

    public struct Section: Identifiable, Equatable, Sendable {
        public var id: String
        /// Nil for the leading section holding the planner row.
        public var title: String?
        /// Such as "2/4".
        public var progress: String?
        public var rows: [Row]

        public init(id: String, title: String? = nil, progress: String? = nil, rows: [Row]) {
            self.id = id
            self.title = title
            self.progress = progress
            self.rows = rows
        }
    }

    public var sections: [Section]

    public var allRows: [Row] { sections.flatMap(\.rows) }

    /// `plannerAsks` is whether the planner has a question open in its chat, which the run
    /// itself does not record.
    public init(_ run: OrchestratorRun, plannerAsks: Bool = false) {
        var sections = [Section(id: "planner", rows: [Self.plannerRow(run, asks: plannerAsks)])]

        for milestone in run.plan.milestones {
            let tasks = milestone.tasks.filter { $0.status != .dropped }
            var rows = tasks.map { Self.taskRow($0, hold: run.hold) }
            let rounds = run.reviews.filter { $0.milestoneID == milestone.id }
            rows += rounds.map { Self.reviewRow($0, latest: $0.round == rounds.map(\.round).max(), run: run) }
            let done = tasks.filter { $0.status == .done }.count
            sections.append(Section(
                id: milestone.id,
                title: milestone.title.isEmpty ? milestone.id : milestone.title,
                progress: tasks.isEmpty ? nil : "\(done)/\(tasks.count)",
                rows: rows
            ))
        }

        if !run.revisions.isEmpty {
            sections.append(Section(id: "revisions", title: "Plan changes", rows: run.revisions.map { note in
                Row(
                    id: .revision(note.revision),
                    title: "Plan revised",
                    symbolName: "arrow.triangle.2.circlepath",
                    detail: "+\(note.addedTaskIDs.count) -\(note.droppedTaskIDs.count)"
                )
            }))
        }

        var closing: [Row] = []
        let finals = run.reviews.filter { $0.milestoneID == nil }
        closing += finals.map { Self.reviewRow($0, latest: $0.round == finals.map(\.round).max(), run: run) }
        if run.phase == .completed || run.phase == .stopped {
            closing.append(Row(
                id: .summary,
                title: "Summary",
                status: run.phase == .completed ? .done : nil,
                symbolName: "list.bullet.clipboard"
            ))
        }
        if !closing.isEmpty { sections.append(Section(id: "closing", title: "Wrap-up", rows: closing)) }

        self.sections = sections
    }

    /// The row the run is busy with or waiting on, for a selection that follows the work: the task or review
    /// the hold names (for a run cut off by a relaunch, the first task it cut off), else the first running
    /// task, else a running review, else the planner while planning or awaiting approval, else the summary
    /// when finished. Between steps it stays on the task that ran last, so a selection that follows does not
    /// jump to the planner and back while a checkpoint is recorded; with nothing run yet it is the planner.
    /// Never nil, so the tab always has a row to show and highlight.
    public static func activeItem(of run: OrchestratorRun) -> RunItemID {
        let visible = Set(run.plan.allTasks.filter { $0.status != .dropped }.map(\.id))
        switch run.hold {
        case .blocker(let id, _), .stalled(let id), .checkFailed(let id), .checkpointFailed(let id, _):
            if visible.contains(id) { return .task(id) }
        case .signOff(let id):
            if let item = latestReview(of: id, in: run) { return item }
        case .reviewCapReached(let id):
            if let item = latestReview(of: id, in: run) { return item }
        case .plannerNeedsUser:
            return .planner
        case .interrupted:
            if let cut = run.plan.allTasks.first(where: { $0.status == .interrupted }) { return .task(cut.id) }
        default:
            break
        }
        if let running = run.plan.allTasks.first(where: { $0.status == .running }) {
            return .task(running.id)
        }
        if let review = run.reviews.last(where: { $0.verdict == nil }) {
            return .review(milestoneID: review.milestoneID, round: review.round)
        }
        switch run.phase {
        case .planning, .awaitingPlanApproval, .replanning: return .planner
        case .completed, .stopped: return .summary
        default: break
        }
        if let last = run.attempts.last(where: { visible.contains($0.taskID) }) { return .task(last.taskID) }
        return .planner
    }

    /// A few lines such as "done  Add schema" for a text preview of the run. Rows without a state are left out.
    public static func text(of run: OrchestratorRun, limit: Int) -> String {
        guard limit > 0 else { return "" }
        let lines = RunOutline(run).allRows.compactMap { row -> String? in
            guard let status = row.status else { return nil }
            return "\(label(of: status))  \(row.title)"
        }
        guard lines.count > limit else { return lines.joined(separator: "\n") }
        let shown = max(limit - 1, 0)
        return (lines.prefix(shown) + ["and \(lines.count - shown) more"]).joined(separator: "\n")
    }

    private static func label(of status: RunItemStatus) -> String {
        switch status {
        case .queued: "queued"
        case .working: "working"
        case .needsUser: "needs you"
        case .done: "done"
        case .failed: "failed"
        case .blocked: "blocked"
        case .interrupted: "interrupted"
        }
    }

    private static func latestReview(of milestoneID: String?, in run: OrchestratorRun) -> RunItemID? {
        run.reviews.filter { $0.milestoneID == milestoneID }.map(\.round).max()
            .map { .review(milestoneID: milestoneID, round: $0) }
    }

    private static func plannerRow(_ run: OrchestratorRun, asks: Bool) -> Row {
        let status: RunItemStatus
        if case .plannerNeedsUser = run.hold {
            status = .needsUser
        } else if asks {
            status = .needsUser
        } else if run.agentSessions.isEmpty, run.goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // A new run has a planner to show before it has anything for it to do.
            status = .queued
        } else {
            switch run.phase {
            // A paused or cut-off run has no planner at work, whatever its phase says.
            case .planning, .replanning: status = run.hold == .userPaused || run.hold == .interrupted ? .interrupted : .working
            case .awaitingPlanApproval: status = .needsUser
            default: status = .done
            }
        }
        return Row(id: .planner, title: "Planner", status: status, symbolName: "sparkles")
    }

    private static func taskRow(_ task: PlanTask, hold: RunHold?) -> Row {
        var status: RunItemStatus
        switch task.status {
        case .pending: status = .queued
        case .running: status = .working
        case .done: status = .done
        case .failed: status = .failed
        case .blocked: status = .blocked
        case .interrupted: status = .interrupted
        case .dropped: status = .queued
        }
        switch hold {
        case .blocker(let id, _), .stalled(let id), .checkFailed(let id), .checkpointFailed(let id, _):
            if id == task.id { status = .needsUser }
        default:
            break
        }
        var detail: String?
        if case .fix = task.origin {
            detail = "fix"
        } else if task.kind == .readOnly {
            detail = "read-only"
        }
        return Row(id: .task(task.id), title: task.title.isEmpty ? task.id : task.title, status: status, detail: detail)
    }

    private static func reviewRow(_ review: ReviewRound, latest: Bool, run: OrchestratorRun) -> Row {
        var status: RunItemStatus
        var detail: String?
        switch review.verdict {
        case nil:
            status = run.hold == .interrupted ? .interrupted : .working
        case .pass:
            status = .done
        case .changesRequested:
            status = .done
            let n = review.findings.count
            detail = "\(n) \(n == 1 ? "finding" : "findings")"
        }
        if latest {
            switch run.hold {
            case .signOff(let id) where id == review.milestoneID: status = .needsUser
            case .reviewCapReached(let id) where id == review.milestoneID: status = .needsUser
            default: break
            }
        }
        let title: String
        if review.milestoneID == nil {
            title = "Final review"
        } else {
            title = review.round > 1 ? "Review, round \(review.round)" : "Review"
        }
        return Row(
            id: .review(milestoneID: review.milestoneID, round: review.round),
            title: title,
            status: status,
            symbolName: "checkmark.seal",
            detail: detail
        )
    }
}
