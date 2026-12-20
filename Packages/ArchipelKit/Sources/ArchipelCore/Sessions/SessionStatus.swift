import Foundation

/// Why a session wants the user.
public enum AttentionReason: String, Codable, Sendable {
    /// The agent is blocked on a tool or command approval.
    case permission
    /// The agent asked something and is waiting for an answer.
    case question
}

public enum SessionStatus: Equatable, Sendable {
    /// Known to the app but no process is running (fresh, or not yet resumed after relaunch).
    case notStarted
    case starting
    case working
    case needsAttention(AttentionReason)
    /// The agent completed its turn and is waiting at its prompt.
    case finished
    case exited(code: Int32)

    public var needsUser: Bool {
        if case .needsAttention = self { return true }
        return false
    }

    /// A turn is running or blocked on an answer. Leaving this state is what ends a turn, and it is
    /// the only state an interruption can come from.
    public var isMidTurn: Bool {
        self == .working || needsUser
    }
}

/// Everything the app learns about a running session, from either channel:
/// agent hooks (precise) or the terminal itself (generic, works for any CLI).
public enum AgentEvent: Equatable, Sendable {
    /// The app spawned the process.
    case launched
    /// The agent reported that it is up and at its prompt.
    case sessionStarted
    case promptSubmitted
    /// Tool use or other proof that the agent is busy.
    case activity
    /// `subagent` is the id of the subagent that asked, or nil when the main agent did.
    /// `isPartial` says the message leaves out some of what is being asked, so reading it is not
    /// enough to decide on the request.
    case attentionRequested(AttentionReason, message: String?, subagent: String? = nil, isPartial: Bool = false)
    /// The agent's own notice about a request it has usually reported already, with less detail and
    /// without saying who asked. It only counts when no request is pending yet.
    case attentionReminder(AttentionReason, message: String?)
    /// The agent is deciding on a request that may never reach the user: it reports the request
    /// before it knows whether a person or its own reviewer will answer. Nothing the user sees
    /// changes until `attentionConfirmed`.
    case attentionPrepared(AttentionReason, message: String?, subagent: String? = nil, isPartial: Bool = false)
    /// The agent put a prompt in front of the user. It does not say what is asked or by whom; the
    /// latest `attentionPrepared` did. `message` is only shown when no such request is known.
    case attentionConfirmed(AttentionReason, message: String?)
    /// `backgroundTasks` is how many shells, monitors and the like the agent left running, or nil
    /// when the agent does not say. Subagents are not among them: they report themselves.
    /// `subagents` are the ids of those still running when the turn ends, or nil when the agent
    /// does not say. `tasks` are the ids of the shells and the like that `backgroundTasks` counts,
    /// or nil when the agent does not name them.
    case turnFinished(message: String?, backgroundTasks: Int? = nil, subagents: [String]? = nil, tasks: [String]? = nil)
    /// How many shells and the like the agent has running in the background changed, between
    /// turns as well. From an agent that reports each one as it starts and ends.
    case backgroundTasksChanged(Int)
    /// The user stopped the turn, or dismissed its request, at the terminal. The agent is back at
    /// its prompt without a result.
    case turnInterrupted
    /// OSC 9 / OSC 777 desktop notification from the terminal.
    case terminalNotification(title: String, body: String)
    case bell
    case processExited(code: Int32)
    /// An agent the user started by hand in a shell tab exited, and the shell's prompt is back. The
    /// terminal itself keeps running, so this is not an exit.
    case agentLeft
    /// Claude started a subagent. Ids are Claude's `agent_id`.
    case subagentStarted(id: String)
    /// A hook fired from inside a subagent, such as one of its tool calls. `startedTask` is the id
    /// of the shell or the like that call left running in the background, if it did.
    case subagentActivity(id: String, startedTask: String? = nil)
    /// The subagent stopped responding. That is not always its end: one that stops while a task
    /// it started is still running is only waiting for it, and Claude resumes it under the same
    /// id when the task ends. `runningTasks` are the ids of the shells and the like the session
    /// still has running, or nil when the agent does not say.
    case subagentFinished(id: String, runningTasks: [String]? = nil)
}
