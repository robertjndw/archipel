import Foundation

/// What a run has to say to someone who is not looking at it.
public enum RunAttentionState: Equatable, Sendable {
    /// Nothing: no goal yet, paused, stopped, or cut off by a relaunch and waiting to be resumed.
    case idle
    case working
    /// Blocked until the user decides or answers something.
    case waiting(AttentionReason, String?)
    /// The planner said something in its chat and it is the user's turn, like any chat.
    case replied(String?)
    case finished(String?)
}

/// Runs report through the same status events sessions do, under their own id. Everything that
/// sums up, badges or announces sessions then covers runs without knowing about them, and the
/// unread mark and its rules stay in one place.
public enum RunAttention {
    /// `pendingPermission` is what the oldest unanswered permission request wants to do, and
    /// `pendingQuestion` what the oldest question an agent asked in its chat says.
    public static func state(
        of run: OrchestratorRun, pendingPermission: String?, pendingQuestion: String? = nil, persistenceFailed: Bool = false
    ) -> RunAttentionState {
        if persistenceFailed { return .waiting(.question, "This run could not be saved, so it has stopped.") }
        switch run.phase {
        case .completed:
            return .finished(summary(of: run))
        case .stopped:
            return .idle
        default:
            break
        }
        // A request is about a tool call that is waiting right now, which is more pressing than
        // whatever the run as a whole is held for.
        if let pendingPermission { return .waiting(.permission, pendingPermission) }
        // A question holds its agent's turn the same way, until it is answered in the chat.
        if let pendingQuestion { return .waiting(.question, pendingQuestion) }
        if let hold = run.hold { return state(for: hold, in: run) }
        switch run.phase {
        case .planning:
            guard let planner = run.agentSessions.last(where: { $0.role == .planner }) else { return .idle }
            return planner.awaitingReply ? .working : .replied(nil)
        case .awaitingPlanApproval:
            let count = run.plan.allTasks.count
            return .waiting(.question, "Plan ready: \(count) \(count == 1 ? "task" : "tasks")")
        case .executing, .reviewing, .replanning, .finalReview:
            return .working
        case .completed, .stopped:
            return .idle
        }
    }

    private static func state(for hold: RunHold, in run: OrchestratorRun) -> RunAttentionState {
        func title(_ taskID: String) -> String {
            run.plan.task(id: taskID).map { $0.title.isEmpty ? $0.id : $0.title } ?? "A task"
        }
        func milestone(_ id: String) -> String {
            run.plan.milestones.first { $0.id == id }.map { $0.title.isEmpty ? $0.id : $0.title } ?? "A milestone"
        }
        switch hold {
        case .userPaused, .interrupted:
            // The user paused it, or will see it when they come back to it. Neither is news.
            return .idle
        case .blocker(let taskID, let question):
            return .waiting(.question, "\(title(taskID)) asks: \(question)")
        case .signOff(let milestoneID):
            return .waiting(.question, "\(milestone(milestoneID)) is ready for you to look over.")
        case .stalled(let taskID):
            return .waiting(.question, taskID.isEmpty ? "The agent has gone quiet." : "\(title(taskID)) has gone quiet.")
        case .limit(let kind):
            let what = switch kind {
            case .sessions: "its limit of agent sessions"
            case .replans, .replansWithoutProgress: "its limit of plan revisions"
            case .tasks: "its limit of tasks"
            }
            return .waiting(.question, "The run reached \(what).")
        case .reviewCapReached:
            return .waiting(.question, "The review still finds problems after its last round.")
        case .checkFailed(let taskID):
            return .waiting(.question, "\(title(taskID)) did not pass its checks.")
        case .checkpointFailed(let taskID, let message):
            return .waiting(.question, "\(title(taskID)) could not be recorded in git. \(message)")
        case .agentUnavailable(_, let message):
            return .waiting(.question, message)
        case .plannerNeedsUser(let question):
            // While planning this is the planner's turn of the conversation. Mid-run it stops the run.
            if case .planning = run.phase { return .replied(question) }
            return .waiting(.question, question)
        }
    }

    private static func summary(of run: OrchestratorRun) -> String {
        let done = run.progress.done
        return "\(done) \(done == 1 ? "task" : "tasks") done"
    }

    /// The events that take a status from `old` to `new`. Empty when nothing changed.
    public static func events(from old: RunAttentionState, to new: RunAttentionState) -> [AgentEvent] {
        guard old != new else { return [] }
        switch new {
        case .working:
            return [.promptSubmitted]
        case .waiting(let reason, let message):
            return [.attentionRequested(reason, message: message)]
        case .replied(let message), .finished(let message):
            // Only a result that follows work is marked unread, so one that arrives from rest,
            // as a run restored at launch does, is told as work that just ended.
            return old == .working ? [.turnFinished(message: message)] : [.promptSubmitted, .turnFinished(message: message)]
        case .idle:
            switch old {
            case .working, .waiting: return [.turnInterrupted]
            case .idle, .replied, .finished: return []
            }
        }
    }
}
