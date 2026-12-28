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
    /// `pendingQuestion` what the oldest question an agent asked in its chat says. `userTurns` are
    /// the sessions at work on something the user typed, which the run itself does not record.
    public static func state(
        of run: OrchestratorRun, pendingPermission: String?, pendingQuestion: String? = nil, persistenceFailed: Bool = false,
        userTurns: Set<UUID> = []
    ) -> RunAttentionState {
        if persistenceFailed { return .waiting(.question, String(localized: "This run couldn't be saved, so it has stopped.")) }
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
        if run.hold != nil {
            guard let hold = run.openHold(userTurns: userTurns), !run.isPausing else { return .working }
            let state = state(for: hold, in: run)
            // A paused run is quiet, but a chat of it that the user typed into is not.
            return state == .idle && !userTurns.isEmpty ? .working : state
        }
        switch run.phase {
        case .planning:
            guard let planner = run.agentSessions.last(where: { $0.role == .planner }) else { return .idle }
            return isWorking(planner) || userTurns.contains(planner.id) ? .working : .replied(nil)
        case .awaitingPlanApproval:
            let count = run.plan.allTasks.count
            return .waiting(.question, String(localized: "Plan ready: \(count) \(count == 1 ? String(localized: "task") : String(localized: "tasks"))"))
        case .executing, .reviewing, .replanning, .finalReview:
            return .working
        case .completed, .stopped:
            return .idle
        }
    }

    private static func state(for hold: RunHold, in run: OrchestratorRun) -> RunAttentionState {
        switch hold {
        case .userPaused, .interrupted:
            // The user paused it, or will see it when they come back to it. Neither is news.
            return .idle
        case .plannerNeedsUser(let question) where run.phase == .planning && !question.isEmpty:
            // While planning this is the whole of the planner's reply, not always a question.
            return .waiting(.question, question)
        default:
            break
        }
        return .waiting(.question, hold.message(taskTitle: run.titleOfTask, milestoneTitle: run.titleOfMilestone))
    }

    /// Whether a planner session still owes its turn: waiting on its reply, still starting, or
    /// holding a prompt it has yet to send. Until then the conversation is not the user's turn.
    public static func isWorking(_ planner: RunAgentSession) -> Bool {
        planner.awaitingReply || (planner.endedAt == nil && (!planner.isReady || planner.heldPrompt != nil))
    }

    private static func summary(of run: OrchestratorRun) -> String {
        let done = run.progress.done
        return String(localized: "\(done) \(done == 1 ? String(localized: "task") : String(localized: "tasks")) done")
    }

    /// The activity of a run that was already over when it was loaded, as read: its end was announced when
    /// it happened. Nil for any other run, whose state goes through `events`.
    public static func activity(reopening state: RunAttentionState) -> SessionActivity? {
        guard case .finished(let message) = state else { return nil }
        return SessionActivity(status: .finished, lastMessage: message, completedTurn: true)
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
            // Only a result that follows work is marked unread, so one that arrives from rest is told
            // as work that just ended.
            return old == .working ? [.turnFinished(message: message)] : [.promptSubmitted, .turnFinished(message: message)]
        case .idle:
            switch old {
            case .working, .waiting: return [.turnInterrupted]
            case .idle, .replied, .finished: return []
            }
        }
    }
}

extension OrchestratorRun {
    /// The hold as far as it still asks something of the user. Nil while the agent is at work on
    /// their answer: the run holds until that turn has ended, but not for them.
    public func openHold(userTurns: Set<UUID>) -> RunHold? {
        guard let hold else { return nil }
        let answeredIn: UUID? = switch hold {
        case .blocker(let taskID, _): attempts.last { $0.taskID == taskID }?.sessionID
        case .plannerNeedsUser: agentSessions.last { $0.role == .planner && $0.endedAt == nil }?.id
        default: nil
        }
        guard let answeredIn, isAnswering(answeredIn, userTurns: userTurns) else { return hold }
        return nil
    }

    /// The engine's own turn counts as well: a reply it could not read is sent back once more.
    func isAnswering(_ session: UUID, userTurns: Set<UUID>) -> Bool {
        userTurns.contains(session) || agentSession(session)?.awaitingReply == true
    }
}

extension RunHold {
    /// What the run is held for, in a sentence or two. The run's own bar and everything that
    /// announces the run outside its tab say the same thing.
    public func message(taskTitle: (String) -> String, milestoneTitle: (String) -> String) -> String {
        switch self {
        case .userPaused:
            return String(localized: "The run is paused.")
        case .interrupted:
            return String(localized: "This run was interrupted when Archipel quit.")
        case .blocker(let id, let question):
            return question.isEmpty ? String(localized: "\(taskTitle(id)) has a question for you.") : String(localized: "\(taskTitle(id)) asks: \(question)")
        case .signOff(let id):
            return String(localized: "\(milestoneTitle(id)) is done. Look over the changes, then continue.")
        case .stalled(let id):
            return id.isEmpty ? String(localized: "The agent has gone quiet.") : String(localized: "\(taskTitle(id)) has gone quiet.")
        case .limit(let kind):
            let what = switch kind {
            case .sessions: String(localized: "its limit of agent sessions")
            case .replans: String(localized: "its limit of plan revisions")
            case .replansWithoutProgress: String(localized: "its limit of plan revisions without progress")
            case .tasks: String(localized: "its limit of tasks")
            }
            return String(localized: "The run reached \(what).")
        case .reviewCapReached(let id):
            let scope = id.map { String(localized: "The review of \(milestoneTitle($0))") } ?? String(localized: "The final review")
            return String(localized: "\(scope) still finds problems after its last round. Continuing accepts the changes as they are.")
        case .checkFailed(let id):
            return String(localized: "\(taskTitle(id)) didn't pass its checks.")
        case .checkpointFailed(let id, let message):
            // An empty id is the base checkpoint, which belongs to no task.
            let subject = id.isEmpty ? String(localized: "The run's starting point") : taskTitle(id)
            return String(localized: "\(subject) couldn't be recorded in git. \(message)")
        case .agentUnavailable(let role, let message):
            guard message.isEmpty else { return message }
            let agent = switch role {
            case .planner: String(localized: "planner")
            case .worker: String(localized: "worker")
            case .reviewer: String(localized: "reviewer")
            }
            return String(localized: "The \(agent)'s agent isn't available.")
        case .plannerNeedsUser(let question):
            return question.isEmpty ? String(localized: "The planner has a question for you.") : String(localized: "The planner asks: \(question)")
        case .branchChanged(let expected, let current):
            return current.isEmpty
                ? String(localized: "This run works on \(expected), but the worktree isn't on a branch now.")
                : String(localized: "This run works on \(expected), but the worktree is on \(current) now.")
        }
    }
}

extension OrchestratorRun {
    /// A task's title for a message, or its id when it has none or is gone.
    func titleOfTask(_ id: String) -> String {
        guard let task = plan.task(id: id) else { return id }
        return task.title.isEmpty ? task.id : task.title
    }

    func titleOfMilestone(_ id: String) -> String {
        guard let milestone = plan.milestones.first(where: { $0.id == id }) else { return id }
        return milestone.title.isEmpty ? milestone.id : milestone.title
    }
}
