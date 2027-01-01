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
    /// A tool call of the main agent begins, named as in `toolFinished`. An earlier one can still be
    /// waiting for approval, since calls run side by side.
    case toolStarted(call: String)
    /// A tool call of the main agent ended. Calls run side by side, so this only answers a request
    /// for that very call. `call` is what `attentionRequested` would have said to ask for it.
    case toolFinished(call: String)
    /// `subagent` is the id of the subagent that asked, or nil when the main agent did.
    /// `isPartial` says the message leaves out some of what is being asked, so reading it is not
    /// enough to decide on the request. `request` is the agent's id for it, from an agent that can be
    /// answered by id. `namesCall` is false when the message is not about a tool call that will be
    /// reported by the same words once it ends. `closesByID` is for an agent that reports every open
    /// request and the end of each with `requestClosed`, instead of only the one it shows.
    case attentionRequested(AttentionReason, message: String?, subagent: String? = nil, isPartial: Bool = false, request: String? = nil, namesCall: Bool = true, closesByID: Bool = false)
    /// The request with this id was answered or withdrawn. The others keep waiting.
    case requestClosed(id: String)
    /// Nothing waits for an answer any more, and no turn is running that would go on with one. A
    /// request answered during a turn is followed by `activity` instead.
    case attentionSettled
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
    /// `subagents` are the ids of those still running when the turn ends, and `tasks` the shells,
    /// workflows and the like the agent left running. Either is nil when the agent does not say.
    case turnFinished(message: String?, subagents: [String]? = nil, tasks: [BackgroundTask]? = nil)
    /// The main agent started a background task, with a call that ended by doing so; see
    /// `toolFinished`. Without one it counts as `activity`.
    case backgroundTaskStarted(BackgroundTask, call: String? = nil)
    /// The turn ended in an error, such as a rate limit, and the agent is back at its prompt.
    /// `message` is the error text.
    case turnFailed(message: String?)
    /// The agent never got to its prompt, and can be started again without a new launch, as a chat can.
    /// `message` says what is wrong.
    case startFailed(message: String?)
    /// The full list of background tasks changed. Only from agents that report each task as it
    /// starts and ends, also between turns.
    case backgroundTasksChanged([BackgroundTask])
    /// These tasks or subagents ended and no turn followed, for example because the user stopped
    /// them.
    case backgroundTasksEnded(Set<String>)
    /// These tasks turned out to be servers.
    case backgroundTasksAreServers(Set<String>)
    /// The user stopped the turn or dismissed its request. The agent is back at its prompt without a
    /// result.
    case turnInterrupted
    /// OSC 9 / OSC 777 desktop notification from the terminal.
    case terminalNotification(title: String, body: String)
    case bell
    /// `isShell` is for a shell the user types into, which ends with the code of its last command.
    case processExited(code: Int32, isShell: Bool = false)
    /// An agent the user started by hand in a shell tab exited, and the shell's prompt is back. The
    /// terminal itself keeps running, so this is not an exit.
    case agentLeft
    /// Claude started a subagent. Ids are Claude's `agent_id`.
    case subagentStarted(id: String)
    /// A hook fired from inside a subagent, such as one of its tool calls. `startedTask` is the id
    /// of the shell or the like that call left running in the background, if it did. `startedCall` and
    /// `finishedCall` name a call that began or ended, as in `toolStarted` and `toolFinished`.
    case subagentActivity(id: String, startedTask: String? = nil, startedCall: String? = nil, finishedCall: String? = nil)
    /// The subagent stopped responding. That is not always its end: one that stops while a task
    /// it started is still running is only waiting for it, and Claude resumes it under the same
    /// id when the task ends. `runningTasks` are the ids of the shells and the like the session
    /// still has running, or nil when the agent does not say. `reportsBack` means the main
    /// agent will pick up the result, starting a new turn if none is running.
    case subagentFinished(id: String, runningTasks: [String]? = nil, reportsBack: Bool = false)

    /// Adds what the app knows to be running to the list a turn ended with. The agent leaves out what it
    /// doesn't know of, which would otherwise count as ended.
    public func listing(_ others: [BackgroundTask]) -> AgentEvent {
        guard case .turnFinished(let message, let subagents, let tasks?) = self, !others.isEmpty else { return self }
        return .turnFinished(message: message, subagents: subagents, tasks: tasks + others)
    }
}
