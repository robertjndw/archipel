import Foundation

/// Live, non-persisted state of one session, derived purely from the event stream.
public struct SessionActivity: Equatable, Sendable {
    /// Requests only exist while the session waits for the user, so a status written from
    /// outside `apply` cannot leave one behind.
    public var status: SessionStatus {
        didSet {
            guard !status.needsUser else { return }
            pendingRequests = []
            isTurnRunning = status == .working
        }
    }
    /// The main agent is in a turn, which a pending request alone does not say: a subagent can ask
    /// after the turn it was started in has ended. This is where an answer leaves the session.
    private var isTurnRunning: Bool
    /// Something happened that the user has not looked at yet.
    public var unread: Bool
    public var lastMessage: String?
    /// The last turn ran to its end. `.finished` alone also covers an agent that has only just
    /// started and sits at its first prompt, which has nothing to show as done.
    public var completedTurn: Bool
    /// The last turn ended in an error. The status is still `.finished`, since the agent is back at
    /// its prompt, but this must not be shown as a result.
    public private(set) var failedTurn = false {
        didSet { if !failedTurn { failedStart = false } }
    }
    /// What failed was the agent's start. The next start that works clears it.
    public private(set) var failedStart = false
    /// What the last turn ended with, a result or an error. A subagent that asks after it takes over
    /// `lastMessage` until it has its answer.
    private var turnMessage: String?
    /// Subagents the agent has running, for the "+3" next to its status.
    public var subagents = SubagentRoster()
    /// Shells, workflows and other tasks running in the background. A terminal session only gets a
    /// new list when a turn ends.
    public private(set) var tasks: [BackgroundTask] = []
    /// Ids of the tasks that are servers.
    private var servers: Set<String> = []
    /// What the agent is waiting for an answer to, oldest first. Usually one, but subagents ask
    /// independently of each other and of the main agent. A status of `needsAttention` set from
    /// outside comes without one and is treated as a request nobody claimed.
    public private(set) var pendingRequests: [PendingRequest] = []
    /// Requests the agent described without saying whether the user gets to see them, oldest
    /// first and one per asker. One becomes pending when the agent confirms its prompt.
    private var preparedRequests: [PendingRequest] = []
    /// The user sent something into the terminal and no turn has been reported to end since. For
    /// an agent whose hooks say nothing about its turns this is the one sign that a turn may be
    /// running: such an agent only ever reports the end of one.
    public private(set) var awaitsTurnEnd = false
    /// The session runs on a machine that nothing comes from at the moment. What is known of it is what
    /// it was last seen doing, and by now it may have finished, asked something or be gone.
    public var isOutOfTouch = false

    public init(status: SessionStatus = .notStarted, unread: Bool = false, lastMessage: String? = nil, completedTurn: Bool = false) {
        self.status = status
        isTurnRunning = status == .working || (status.needsUser && !completedTurn)
        self.unread = unread
        self.lastMessage = Self.displayed(lastMessage)
        self.completedTurn = completedTurn
    }

    public var needsUser: Bool { status.needsUser }

    /// It was at work, or waiting for the user, when its machine was lost. Neither shows as going on:
    /// nobody knows whether it does, and a request can't be answered from here.
    public var isLastKnown: Bool {
        isOutOfTouch && (status == .starting || isUnfinished || needsUser) && !(failedTurn && unread)
    }

    /// One thing the agent asked the user, as far as its hooks described it.
    public struct PendingRequest: Equatable, Sendable {
        public enum Requester: Equatable, Sendable {
            case main
            case subagent(String)
            /// Nothing said who asked, as with Claude's notification standing in for a request
            /// hook that never came. Whoever acts next is taken to have been answered.
            case unknown
        }

        public var reason: AttentionReason
        /// What is being asked, as shown to the user.
        public var summary: String?
        public var requester: Requester
        /// `summary` leaves out some of what is being asked.
        public var isPartial: Bool
        /// The agent's id for the request, when it can be answered by id.
        public var id: String?
        /// `summary` is how the end of the tool call it is about will be reported.
        public var namesCall: Bool
        /// The agent reports the end of this request by its id, whichever one its prompt is showing.
        public var closesByID: Bool

        public init(reason: AttentionReason, summary: String?, requester: Requester, isPartial: Bool = false, id: String? = nil, namesCall: Bool = true, closesByID: Bool = false) {
            self.reason = reason
            self.summary = summary
            self.requester = requester
            self.isPartial = isPartial
            self.id = id
            self.namesCall = namesCall
            self.closesByID = closesByID
        }

        /// Whether `sign` shows that the user has answered. A request that does not say what it is for
        /// takes any call as its own.
        fileprivate func isAnswered(by sign: Sign) -> Bool {
            guard let summary, namesCall, requester != .unknown else { return true }
            return switch sign {
            case .activity: true
            case .callStarted: false
            case .callEnded(let call): SessionActivity.displayed(call) == summary
            }
        }

        /// Whether both can be waiting at once, though the same agent asks. Only tool calls run side by
        /// side. An agent that gives its requests ids reports either only the one it is showing or, with
        /// `closesByID`, all of them.
        fileprivate func waitsBeside(_ other: PendingRequest) -> Bool {
            if closesByID, other.closesByID { return id != other.id }
            guard id == nil, other.id == nil, namesCall, other.namesCall, reason == other.reason, let summary, let next = other.summary else { return false }
            return summary != next
        }

        /// Whether both describe the same prompt, of which one report may have said less.
        public func isSame(as other: PendingRequest) -> Bool {
            var other = other
            if summary == nil || other.summary == nil { other.summary = summary }
            return self == other
        }
    }

    /// What an agent's activity says about its waiting requests.
    fileprivate enum Sign {
        /// It is busy, but names no call.
        case activity
        /// A call began. It may run beside one whose prompt is still up.
        case callStarted
        case callEnded(String)
    }

    /// The request the status and `lastMessage` describe: the newest one.
    public var pendingRequest: PendingRequest? {
        needsUser ? pendingRequests.last : nil
    }

    /// Whether an answer can be typed into the terminal on the strength of the summary alone.
    /// With several requests waiting there is no telling which one the agent's prompt is showing,
    /// and a partial summary does not say what would be approved.
    public var canAnswerUnseen: Bool {
        needsUser && pendingRequests.count <= 1 && pendingRequest?.isPartial != true
    }

    /// Whether the session asks the user something `before` did not: a first request, or another
    /// one taking its place while the status stays the same. Either is news, and what was said
    /// about the earlier one (a banner, its buttons) no longer describes what is waiting.
    public func asksSomethingNew(since before: SessionActivity) -> Bool {
        needsUser && (status != before.status || !Self.isSame(pendingRequest, before.pendingRequest))
    }

    private static func isSame(_ request: PendingRequest?, _ other: PendingRequest?) -> Bool {
        guard let request, let other else { return request == other }
        return request.isSame(as: other)
    }

    /// Longer than a banner or a row ever shows, short enough that a runaway message costs nothing.
    static let messageLimit = 500

    /// Every message kept here ends up in a notification or the sidebar.
    private static func displayed(_ message: String?) -> String? {
        guard let message else { return nil }
        let line = DisplayLine(message, limit: messageLimit, blanks: .dropped).text
        return line.isEmpty ? nil : line
    }

    /// Stopping the session now would throw something away: a turn, a pending answer, or work
    /// the agent left running.
    public var hasWorkInFlight: Bool {
        isBusy || needsUser || !tasks.isEmpty
    }

    /// How many tasks run in the background, servers included.
    public var backgroundTasks: Int { tasks.count }

    /// A finished turn with background subagents or jobs still running is not done yet. `.starting`
    /// is left out on purpose: a tab that is only booting shouldn't hold back another tab's result.
    /// Commands are left out too, because one that never ends would silence the whole worktree and
    /// keep the Mac awake. They only hold back their own session, see `awaitsCommands`.
    public var isBusy: Bool {
        status == .working || subagents.count > 0 || hasRunningJobs
    }

    private var hasRunningJobs: Bool { tasks.contains { $0.kind == .job } }

    /// Commands that aren't known to be servers.
    public var unsettledCommands: [BackgroundTask] {
        tasks.filter { $0.kind == .command && !servers.contains($0.id) }
    }

    /// The last turn completed but left commands running. Doesn't apply to an interrupted or failed
    /// turn, which has no result to hold back.
    private var awaitsCommands: Bool {
        status == .finished && completedTurn && !unsettledCommands.isEmpty
    }

    /// Work is still running, so the last turn must not be shown as finished yet.
    public var isUnfinished: Bool { isBusy || awaitsCommands }

    /// The last turn completed, but its result is held back by running tasks.
    public var awaitsTasks: Bool {
        awaitsCommands || (status == .finished && completedTurn && hasRunningJobs)
    }

    /// Drives the spinner. Unlike `isUnfinished` it includes `.starting`. A pending request wins
    /// over running subagents, so that session shows and counts as waiting, not working. An unseen
    /// error wins as well. Never on for a session nobody hears of, see `isLastKnown`.
    public var showsProgress: Bool {
        !isOutOfTouch && (status == .starting || (isUnfinished && !needsUser && !(failedTurn && unread)))
    }

    /// What no longer holds the result of a session on another machine back. Neither its processes nor
    /// its transcript can be looked at from here, so what looks like a server is taken for one, and
    /// anything else is given up on once nothing was heard of it for as long as of a quiet subagent.
    /// Showing a result early is the cheaper mistake then: the next turn shows its own.
    ///
    /// `quietSince` is when the agent last said what is running, or when it could first be heard again
    /// after that. `ended` can name subagents too. Reads all the commands, so call it off the main actor.
    public func tasksToGiveUp(quietSince: Date, now: Date = Date()) -> (servers: Set<String>, ended: Set<String>) {
        let isLate = now.timeIntervalSince(quietSince) >= SubagentRoster.quietLimit
        let quiet = isLate ? subagents.quiet(at: now) : []
        // The agents of a workflow report themselves, so it goes on for as long as one of them does.
        let isSilent = isLate && quiet.count == subagents.count
        let servers = unsettledCommands.filter { isSilent || $0.command.map(BackgroundServer.isServerByName) == true }
        return (Set(servers.map(\.id)), quiet.union(isSilent ? tasks.lazy.filter { $0.kind == .job }.map(\.id) : []))
    }

    /// Far more than any session has. They can come from a machine that lets them pile up.
    static let taskLimit = 200

    private mutating func setTasks(_ tasks: [BackgroundTask]) {
        self.tasks = tasks
        servers.formIntersection(tasks.map(\.id))
    }

    public mutating func markViewed() {
        unread = false
    }

    /// The user pressed Return in the session's terminal.
    public mutating func inputSubmitted() {
        // Nothing reads what is typed into a process that has exited.
        if case .exited = status { return }
        awaitsTurnEnd = true
    }

    /// A result or a request stays unread until the user actually engages with the session, by
    /// clicking into it or sending a prompt. Merely being on screen is not enough: people leave the
    /// window open and walk away. `isBeingViewed` only quiets the terminal bell, which fires while
    /// someone is typing, and a process that ends from its prompt the way the user ends one.
    public mutating func apply(_ event: AgentEvent, isBeingViewed: Bool, at now: Date = Date()) {
        // A dead process stays dead until the app relaunches it.
        if case .exited = status, event != .launched { return }
        // Only a turn in flight can be interrupted. Anything else is a late report about a turn
        // that has ended some other way since, and must leave its background subagents alone.
        if event == .turnInterrupted, !status.isMidTurn { return }
        let previous = status
        let previousRequest = pendingRequest
        let wasUnfinished = isUnfinished
        // A subagent's request can come after the turn ended, and doesn't start a new one.
        subagents.apply(event, isMidTurn: status.isMidTurn && !completedTurn && !failedTurn, at: now)

        switch event {
        case .launched:
            status = .starting
            unread = false
            lastMessage = nil
            completedTurn = false
            failedTurn = false
            setTasks([])
            awaitsTurnEnd = false
            preparedRequests = []
        case .sessionStarted:
            // Hooks can arrive late, so this must not pull a busy session back to idle.
            // It is also not a result worth badging, hence the early return.
            if failedStart {
                failedTurn = false
                unread = false
            }
            if status == .starting || status == .notStarted { status = .finished }
            return
        case .subagentStarted:
            // Only the roster changes.
            break
        case .subagentFinished(let id, _, _):
            // The last subagent of an ended turn leaving is when that turn's result is finally
            // ready, which the check below picks up. A subagent that leaves also takes its
            // request with it.
            settleRequests { $0 == .subagent(id) }
            preparedRequests.removeAll { $0.requester == .subagent(id) }
        case .subagentActivity(let id, _, let started, let ended):
            // A background subagent keeps calling tools after the main turn has ended, and that
            // must not reopen the turn. The one status it does change is its own request: a
            // subagent's permission prompt is reported as the session's, and the end of the call it
            // was for means the user answered it. A tool call from any other subagent says
            // nothing about a request someone else is known to have made. One nobody claimed is
            // taken as answered by whoever acts next.
            let sign = ended.map(Sign.callEnded) ?? (started == nil ? .activity : .callStarted)
            settleRequests(by: sign) { $0 == .subagent(id) || $0 == .unknown }
            dropPrepared(from: .subagent(id), by: sign)
        case .promptSubmitted:
            preparedRequests = []
            completedTurn = false
            failedTurn = false
            status = .working
            // Typing the next prompt is the clearest sign the last result was seen.
            unread = false
        case .activity, .toolStarted, .toolFinished, .backgroundTaskStarted:
            // Recorded right away, because a turn that fails doesn't list its running tasks.
            if case .backgroundTaskStarted(let task, _) = event, tasks.count < Self.taskLimit, !tasks.contains(where: { $0.id == task.id }) { setTasks(tasks + [task]) }
            let sign: Sign = switch event {
            case .toolFinished(let call), .backgroundTaskStarted(_, let call?): .callEnded(call)
            case .toolStarted: .callStarted
            default: .activity
            }
            dropPrepared(from: .main, by: sign)
            completedTurn = false
            failedTurn = false
            // The main agent can go on calling tools while one of its subagents waits for an
            // answer, and the session is still blocked on that.
            if status.needsUser {
                isTurnRunning = true
                settleRequests(by: sign) { $0 == .main || $0 == .unknown }
            } else {
                status = .working
            }
        case .attentionRequested(let reason, let message, let subagent, let isPartial, let request, let namesCall, let closesByID):
            let requester = subagent.map(PendingRequest.Requester.subagent) ?? .main
            ask(PendingRequest(reason: reason, summary: Self.displayed(message), requester: requester, isPartial: isPartial, id: request, namesCall: namesCall, closesByID: closesByID))
        case .requestClosed(let id):
            guard status.needsUser, pendingRequests.contains(where: { $0.id == id }) else { break }
            pendingRequests.removeAll { $0.id == id }
            showNextRequest(orSettleTo: isTurnRunning ? .working : .finished)
        case .attentionSettled:
            guard status.needsUser else { return }
            leaveRequests(for: .finished)
            // What is left unread is how the turn before the request ended, if it did.
            unread = unread && (completedTurn || failedTurn)
            return
        case .attentionPrepared(let reason, let message, let subagent, let isPartial):
            let requester = subagent.map(PendingRequest.Requester.subagent) ?? .main
            preparedRequests.removeAll { $0.requester == requester }
            preparedRequests = preparedRequests.suffix(SubagentRoster.countLimit)
            preparedRequests.append(PendingRequest(reason: reason, summary: Self.displayed(message), requester: requester, isPartial: isPartial))
            // A request the same asker already has on screen stays: no report says it was answered.
            return
        case .attentionConfirmed(let reason, let message):
            // The agent asks about a request right after describing it, so the newest one is the
            // one on screen. Without one there is only the notice, which says too little to answer
            // from.
            if let index = preparedRequests.lastIndex(where: { $0.reason == reason }) {
                ask(preparedRequests.remove(at: index))
            } else {
                ask(PendingRequest(reason: reason, summary: Self.displayed(message), requester: .unknown, isPartial: true))
            }
        case .attentionReminder(let reason, let message):
            // The request itself said what is being asked and by whom, and this must not replace
            // either. It stands in for the request only when the agent sent none, or fills in what
            // is being asked when nothing said so yet.
            let message = Self.displayed(message)
            if let message, status.needsUser, let request = pendingRequests.last, request.summary == nil {
                pendingRequests[pendingRequests.count - 1].summary = message
                lastMessage = message
            } else if !status.needsUser {
                pendingRequests = [PendingRequest(reason: reason, summary: message, requester: .unknown, isPartial: true)]
                status = .needsAttention(reason)
                lastMessage = message ?? lastMessage
            }
        case .turnFinished(let message, _, let tasks):
            completedTurn = true
            failedTurn = false
            awaitsTurnEnd = false
            // An older message belongs to an earlier turn or a request.
            lastMessage = Self.displayed(message)
            turnMessage = lastMessage
            if let tasks { setTasks(tasks) }
            endTurnKeepingSubagentRequests()
        case .turnFailed(let message):
            completedTurn = false
            failedTurn = true
            awaitsTurnEnd = false
            lastMessage = Self.displayed(message) ?? lastMessage
            turnMessage = lastMessage
            endTurnKeepingSubagentRequests()
            // Shown even while other work is running, which may well fail the same way.
            unread = true
            return
        case .startFailed(let message):
            completedTurn = false
            failedTurn = true
            failedStart = true
            awaitsTurnEnd = false
            preparedRequests = []
            setTasks([])
            lastMessage = Self.displayed(message)
            turnMessage = lastMessage
            // Not `.exited`, which would refuse what the next try reports.
            status = .finished
            unread = true
            return
        case .backgroundTasksChanged(let tasks):
            // The status stays, but a finished turn may have been waiting for the last task. The
            // check below handles that.
            setTasks(tasks)
        case .backgroundTasksEnded(let ids):
            if tasks.contains(where: { $0.kind == .job && ids.contains($0.id) }) { subagents.dropUnlisted() }
            setTasks(tasks.filter { !ids.contains($0.id) })
        case .backgroundTasksAreServers(let ids):
            servers.formUnion(ids.intersection(tasks.map(\.id)))
        case .turnInterrupted:
            preparedRequests = []
            status = .finished
            completedTurn = false
            failedTurn = false
            // The user did this, so there is no result to point them to, and they have seen
            // whatever the turn was asking.
            unread = false
            return
        case .terminalNotification(_, let body):
            lastMessage = Self.displayed(body) ?? lastMessage
            // Fallback for agents without hooks. Only a running turn is promoted, so a precise
            // .permission or a settled .finished is never overwritten by a generic notification.
            if status == .working || status == .starting { status = .needsAttention(.question) }
        case .bell:
            if !isBeingViewed { unread = true }
        case .processExited(let code, let isShell):
            status = .exited(code: code)
            preparedRequests = []
            setTasks([])
            awaitsTurnEnd = false
            // Mostly the user's own `exit`, typed at the prompt. A shell then ends with the code of its
            // last command, which is no crash.
            if code == 0 || isShell, isBeingViewed, !previous.isMidTurn { return }
        case .agentLeft:
            // Idle, but with no completed turn to show. What the agent did is in the scrollback,
            // not in a result the sidebar could link to.
            status = .finished
            completedTurn = false
            failedTurn = false
            setTasks([])
            awaitsTurnEnd = false
            preparedRequests = []
        }

        markUnreadIfSettled(from: previous, wasUnfinished: wasUnfinished)
        // A request that takes another's place is as much news as the first one was.
        if needsUser, !Self.isSame(pendingRequest, previousRequest) { unread = true }
    }

    /// The end of the main agent's turn says nothing about a subagent that goes on in the background
    /// and waits for an answer.
    private mutating func endTurnKeepingSubagentRequests() {
        func goesOn(_ request: PendingRequest) -> Bool {
            if case .subagent(let id) = request.requester { subagents.ids.contains(id) } else { false }
        }
        isTurnRunning = false
        preparedRequests.removeAll { !goesOn($0) }
        pendingRequests.removeAll { !goesOn($0) }
        showNextRequest(orSettleTo: .finished)
    }

    private mutating func ask(_ request: PendingRequest) {
        if request.requester == .main { isTurnRunning = true }
        // An agent shows one prompt at a time, so a second request from the same one replaces
        // its first, unless both are for calls it runs side by side: those wait in line, and
        // which of them the prompt is about is not known. A stand-in is for a request that has now
        // arrived itself.
        pendingRequests.removeAll {
            $0.requester == .unknown || ($0.requester == request.requester && !$0.waitsBeside(request))
        }
        pendingRequests = pendingRequests.suffix(SubagentRoster.countLimit) + [request]
        status = .needsAttention(request.reason)
        lastMessage = request.summary ?? lastMessage
    }

    /// A prepared request was decided without the user if its asker is calling tools again. The start of a
    /// call counts too: a request kept longer could be taken for a later prompt that nobody described.
    private mutating func dropPrepared(from requester: PendingRequest.Requester, by sign: Sign) {
        let sign = if case .callStarted = sign { Sign.activity } else { sign }
        preparedRequests.removeAll { $0.requester == requester && $0.isAnswered(by: sign) }
    }

    /// Takes the requests of the matching askers as answered, as far as `sign` says so.
    private mutating func settleRequests(by sign: Sign = .activity, from answered: (PendingRequest.Requester) -> Bool) {
        guard status.needsUser else { return }
        if pendingRequests.isEmpty {
            guard answered(.unknown) else { return }
        } else {
            let waiting = pendingRequests.filter { !answered($0.requester) || !$0.isAnswered(by: sign) }
            guard waiting.count != pendingRequests.count else { return }
            pendingRequests = waiting
        }
        showNextRequest(orSettleTo: isTurnRunning ? .working : .finished)
    }

    private mutating func showNextRequest(orSettleTo settled: SessionStatus) {
        guard let next = pendingRequests.last else { return leaveRequests(for: settled) }
        status = .needsAttention(next.reason)
        lastMessage = next.summary ?? lastMessage
    }

    private mutating func leaveRequests(for settled: SessionStatus) {
        if needsUser, settled == .finished, completedTurn || failedTurn { lastMessage = turnMessage }
        status = settled
    }

    /// For an answer the app gave itself, such as from a notification's button. No hook reports
    /// it back, or not reliably: Claude sends nothing when a request is denied. `settled` is where
    /// that leaves the session, unless another request is still waiting behind the answered one;
    /// that one then becomes the session's unread request. An answer to a subagent does not set
    /// the main agent to work again after its turn has ended.
    public mutating func resolveRequest(to settled: SessionStatus) {
        let settled = needsUser && settled == .working && !isTurnRunning ? .finished : settled
        if needsUser, !pendingRequests.isEmpty { pendingRequests.removeLast() }
        showNextRequest(orSettleTo: settled)
        unread = needsUser
    }

    /// The user pressed a key in the agent's terminal, and no prompt is on its screen any more. That
    /// answers everything asked so far, since an agent shows the next prompt in place of the last.
    /// `isDismissal` is for Esc, with which the main agent drops its turn as well.
    public mutating func promptLeftScreen(isDismissal: Bool) {
        guard needsUser else { return }
        let dropsTurn = isDismissal && pendingRequests.allSatisfy { $0.requester == .main }
        leaveRequests(for: isTurnRunning && !dropsTurn ? .working : .finished)
        unread = false
    }

    /// Whether the tool call in `event` can mean that a waiting request was turned down, which no hook
    /// reports. If so, check whether its prompt is still on screen.
    ///
    /// Only for a call of whoever asked. Another agent's call says nothing about it, and the prompt can be
    /// hidden for other reasons, such as Claude's transcript drawn over it. The end of a call that ran
    /// beside a question doesn't count either, since a question is not always drawn as a menu.
    public func mayHaveBeenAnswered(before event: AgentEvent) -> Bool {
        let (asker, hasEnded): (PendingRequest.Requester, Bool)
        switch event {
        case .toolStarted: (asker, hasEnded) = (.main, false)
        case .toolFinished: (asker, hasEnded) = (.main, true)
        case .subagentActivity(let id, _, _?, _): (asker, hasEnded) = (.subagent(id), false)
        case .subagentActivity(let id, _, _, _?): (asker, hasEnded) = (.subagent(id), true)
        default: return false
        }
        return needsUser && pendingRequests.contains { $0.requester == asker && !(hasEnded && $0.reason == .question) }
    }

    /// Drops subagents that went quiet for too long. Nothing else may arrive to do it, so the app
    /// calls this on a timer when `subagents.nextExpiry` passes.
    public mutating func expireSubagents(at now: Date = Date()) {
        let wasUnfinished = isUnfinished
        subagents.expire(at: now)
        markUnreadIfSettled(from: status, wasUnfinished: wasUnfinished)
    }

    private mutating func markUnreadIfSettled(from previous: SessionStatus, wasUnfinished: Bool) {
        let becameIdle = wasUnfinished && !isUnfinished && completedTurn
        let settled = status != previous || (status == .finished && becameIdle)
        if settled, Self.isNotable(status), !(status == .finished && isUnfinished) { unread = true }
    }

    private static func isNotable(_ status: SessionStatus) -> Bool {
        switch status {
        case .needsAttention, .finished, .exited: true
        case .notStarted, .starting, .working: false
        }
    }
}
