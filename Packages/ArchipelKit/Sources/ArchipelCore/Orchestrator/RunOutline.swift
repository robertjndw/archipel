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
    case queued, working, done, failed, blocked, interrupted
    case needsUser(AttentionReason)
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

    /// The run itself records none of the rest: `plannerAsks` is whether the planner has a question
    /// open in its chat, `waiting` the rows with a permission request open, and `userTurns` the
    /// sessions at work on something the user typed.
    public init(_ run: OrchestratorRun, plannerAsks: Bool = false, waiting: Set<RunItemID> = [], userTurns: Set<UUID> = []) {
        let answering = Set(run.plan.allTasks.filter { task in
            guard task.status == .blocked, let session = run.attempts.last(where: { $0.taskID == task.id })?.sessionID else { return false }
            return run.isAnswering(session, userTurns: userTurns)
        }.map(\.id))
        var run = run
        run.hold = run.openHold(userTurns: userTurns)

        var sections = [Section(id: "planner", rows: [Self.plannerRow(run, asks: plannerAsks)])]

        for milestone in run.plan.milestones {
            let tasks = milestone.tasks.filter { $0.status != .dropped }
            var rows = tasks.map { Self.taskRow($0, hold: run.hold, isAnswering: answering.contains($0.id)) }
            let rounds = run.reviews.filter { $0.milestoneID == milestone.id }
            rows += rounds.map { Self.reviewRow($0, latest: $0.round == rounds.map(\.round).max(), run: run) }
            // A revision can drop every task of a milestone. While editing a draft the section stays,
            // so the user can add tasks back to it.
            if rows.isEmpty, run.phase != .awaitingPlanApproval { continue }
            let done = tasks.filter { $0.status == .done }.count
            sections.append(Section(
                id: milestone.id,
                title: milestone.title.isEmpty ? milestone.id : milestone.title,
                progress: tasks.isEmpty ? nil : "\(done)/\(tasks.count)",
                rows: rows
            ))
        }

        if !run.revisions.isEmpty {
            sections.append(Section(id: "revisions", title: String(localized: "Plan changes"), rows: run.revisions.map { note in
                Row(
                    id: .revision(note.revision),
                    title: String(localized: "Plan revised"),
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
                title: String(localized: "Summary"),
                status: run.phase == .completed ? .done : nil,
                symbolName: "list.bullet.clipboard"
            ))
        }
        if !closing.isEmpty { sections.append(Section(id: "closing", title: String(localized: "Wrap-up"), rows: closing)) }

        for s in sections.indices {
            for r in sections[s].rows.indices where waiting.contains(sections[s].rows[r].id) {
                sections[s].rows[r].status = .needsUser(.permission)
            }
        }
        self.sections = sections
    }

    /// The rows with a permission request open, oldest first.
    public static func items(waitingFor pending: [PendingPermission], in run: OrchestratorRun) -> [RunItemID] {
        var items: [RunItemID] = []
        for permission in pending {
            let item: RunItemID? = switch permission.role {
            case .planner: .planner
            case .worker: permission.taskID.map { .task($0) }
            case .reviewer: run.reviews.last { $0.sessionID == permission.ask.sessionID }
                .map { .review(milestoneID: $0.milestoneID, round: $0.round) }
            }
            if let item, !items.contains(item) { items.append(item) }
        }
        return items
    }

    /// The row the run is busy with or waiting on, for a selection that follows the work: the task or review
    /// the hold names (for a run cut off by a relaunch, the first task it cut off), else the first running
    /// task, else a running review, else the planner while planning or awaiting approval. A finished or
    /// stopped run is always on its summary. Between steps it stays on the task that ran last, so a selection
    /// that follows does not jump to the planner and back while a checkpoint is recorded; with nothing run
    /// yet it is the planner. Never nil, so the tab always has a row to show and highlight.
    public static func activeItem(of run: OrchestratorRun) -> RunItemID {
        // A run stopped mid-review leaves the round open, and nothing is at work on it.
        guard run.isActive else { return .summary }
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
        return (lines.prefix(shown) + [String(localized: "and \(lines.count - shown) more")]).joined(separator: "\n")
    }

    private static func label(of status: RunItemStatus) -> String {
        switch status {
        case .queued: String(localized: "queued", comment: "State of a run row in a text preview")
        case .working: String(localized: "working", comment: "State of a run row in a text preview")
        case .needsUser: String(localized: "needs you", comment: "State of a run row in a text preview")
        case .done: String(localized: "done", comment: "State of a run row in a text preview")
        case .failed: String(localized: "failed", comment: "State of a run row in a text preview")
        case .blocked: String(localized: "blocked", comment: "State of a run row in a text preview")
        case .interrupted: String(localized: "interrupted", comment: "State of a run row in a text preview")
        }
    }

    private static func latestReview(of milestoneID: String?, in run: OrchestratorRun) -> RunItemID? {
        run.reviews.filter { $0.milestoneID == milestoneID }.map(\.round).max()
            .map { .review(milestoneID: milestoneID, round: $0) }
    }

    private static func plannerRow(_ run: OrchestratorRun, asks: Bool) -> Row {
        let status: RunItemStatus
        if case .plannerNeedsUser = run.hold {
            status = .needsUser(.question)
        } else if asks {
            status = .needsUser(.question)
        } else if run.agentSessions.isEmpty, run.goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // A new run has a planner to show before it has anything for it to do.
            status = .queued
        } else {
            switch run.phase {
            // A held run has no planner at work, whatever its phase says.
            case .planning, .replanning:
                let planner = run.agentSessions.last { $0.role == .planner }?.id
                status = mayBeWorking(run, session: planner) ? .working : .interrupted
            case .awaitingPlanApproval: status = .needsUser(.question)
            default: status = .done
            }
        }
        return Row(id: .planner, title: String(localized: "Planner"), status: status, symbolName: "sparkles")
    }

    /// Whether the planner or a reviewer the run's phase calls for can be at work. Any hold but a
    /// stall stands the run still, as does its end; under a soft pause a turn already under way
    /// still finishes.
    private static func mayBeWorking(_ run: OrchestratorRun, session: UUID?) -> Bool {
        guard run.isActive else { return false }
        switch run.hold {
        case nil, .stalled?: return true
        default: return session.flatMap(run.agentSession)?.awaitingReply == true
        }
    }

    private static func taskRow(_ task: PlanTask, hold: RunHold?, isAnswering: Bool) -> Row {
        var status: RunItemStatus
        switch task.status {
        case .pending: status = .queued
        case .running: status = .working
        case .done: status = .done
        case .failed: status = .failed
        case .blocked: status = isAnswering ? .working : .blocked
        case .interrupted: status = .interrupted
        case .dropped: status = .queued
        }
        switch hold {
        case .blocker(let id, _), .stalled(let id), .checkFailed(let id), .checkpointFailed(let id, _):
            if id == task.id { status = .needsUser(.question) }
        default:
            break
        }
        var detail: String?
        if case .fix = task.origin {
            detail = String(localized: "fix", comment: "Tag on a run task that fixes another task")
        } else if task.kind == .readOnly {
            detail = String(localized: "read-only")
        }
        return Row(id: .task(task.id), title: task.title.isEmpty ? task.id : task.title, status: status, detail: detail)
    }

    private static func reviewRow(_ review: ReviewRound, latest: Bool, run: OrchestratorRun) -> Row {
        var status: RunItemStatus
        var detail: String?
        switch review.verdict {
        case nil:
            status = mayBeWorking(run, session: review.sessionID) ? .working : .interrupted
        case .pass:
            status = .done
        case .changesRequested:
            status = .done
            let n = review.findings.count
            detail = n == 1 ? String(localized: "1 finding") : String(localized: "\(n) findings")
        }
        if latest {
            switch run.hold {
            case .signOff(let id) where id == review.milestoneID: status = .needsUser(.question)
            case .reviewCapReached(let id) where id == review.milestoneID: status = .needsUser(.question)
            default: break
            }
        }
        let name = review.milestoneID == nil ? String(localized: "Final review") : String(localized: "Review")
        let title = review.round > 1 ? String(localized: "\(name), round \(review.round)") : name
        return Row(
            id: .review(milestoneID: review.milestoneID, round: review.round),
            title: title,
            status: status,
            symbolName: "checkmark.seal",
            detail: detail
        )
    }
}
