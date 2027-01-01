import Foundation

/// The subagents a session has running, from Claude's SubagentStart and SubagentStop hooks.
///
/// Anything still listed when the main turn ends is background work, so the turn end leaves it
/// alone. Stops do get lost (an interrupted turn, say), so entries expire after ten quiet minutes,
/// or up to eleven. The app runs a timer for `nextExpiry` because no further hook event may come
/// along to prune them.
///
/// A subagent can be quiet for longer than that and still be running, say while one tool call
/// hangs or it waits on a subagent of its own. Claude lists its running subagents when a turn
/// ends, and that list then replaces the roster. Listed subagents don't
/// expire: a hook reports their end, or the transcript if the user stopped them.
///
/// A subagent that has only a background shell left to wait for stops, and Claude starts it
/// again under the same id when the shell ends. Until then Claude has reported its stop and does
/// not list it as running, but its result is still to come. So it stays on the roster while a
/// task it started is still listed. It expires like any other entry, because a subagent that
/// left a dev server behind when it ended looks the same.
///
/// A background subagent that ends between turns stays on the roster until the turn that handles
/// its result starts. Otherwise the session would look finished for a moment.
public struct SubagentRoster: Equatable, Sendable {
    /// Up to `activityStep` ahead of the clock for a subagent that calls tools, see `noteActivity`.
    private var lastSeen: [String: Date] = [:]
    /// The background tasks each subagent started and that were running when last heard of.
    private var ownTasks: [String: Set<String>] = [:]

    /// Stopped subagents whose result the main agent hasn't picked up yet.
    private var reporting: Set<String> = []

    /// Subagents the agent listed as running when its last turn ended.
    private var listed: Set<String> = []

    static let quietLimit: TimeInterval = 10 * 60
    static let activityStep: TimeInterval = 60
    /// Far more than any session has. The ids come from outside, on another machine from someone
    /// who may want them to pile up.
    static let countLimit = 1000

    public init() {}

    public var count: Int { lastSeen.count }
    public var ids: some Collection<String> { lastSeen.keys }

    /// When the quietest entry runs out, or nil when nothing is running.
    public var nextExpiry: Date? {
        lastSeen.filter { !listed.contains($0.key) }.values.min().map { $0 + Self.quietLimit }
    }

    mutating func expire(at now: Date) {
        lastSeen = lastSeen.filter { listed.contains($0.key) || now.timeIntervalSince($0.value) < Self.quietLimit }
        forgetGone()
    }

    /// Every change to the roster redraws the sidebar, and busy subagents call tools all the time.
    /// So a call puts the date ahead, and the calls of the next minute change nothing. Keeping an
    /// older date instead would drop a subagent up to a minute early.
    private mutating func noteActivity(of id: String, at now: Date) {
        // One further ahead than the step is from before the clock was set back.
        if let seen = lastSeen[id], (0...Self.activityStep).contains(seen.timeIntervalSince(now)) { return }
        lastSeen[id] = now + Self.activityStep
    }

    private mutating func forgetGone() {
        ownTasks = ownTasks.filter { lastSeen[$0.key] != nil }
        reporting.formIntersection(lastSeen.keys)
        listed.formIntersection(lastSeen.keys)
    }

    /// Drops subagents that weren't in Claude's last list. Used when a workflow is stopped, since no
    /// hook reports that its agents stopped too. One that is still running comes back with its next
    /// tool call.
    mutating func dropUnlisted() {
        lastSeen = lastSeen.filter { listed.contains($0.key) }
        forgetGone()
    }

    /// Those that would have expired by now, the listed ones as well.
    func quiet(at now: Date) -> Set<String> {
        Set(lastSeen.filter { now.timeIntervalSince($0.value) >= Self.quietLimit }.keys)
    }

    /// `isMidTurn` is whether the main agent was in a turn when the event arrived.
    mutating func apply(_ event: AgentEvent, isMidTurn: Bool = true, at now: Date) {
        expire(at: now)
        switch event {
        case .subagentStarted(let id):
            guard lastSeen[id] != nil || count < Self.countLimit else { break }
            lastSeen[id] = now
            reporting.remove(id)
        case .subagentActivity(let id, let startedTask, _, _):
            guard lastSeen[id] != nil || count < Self.countLimit else { break }
            noteActivity(of: id, at: now)
            reporting.remove(id)
            if let startedTask, ownTasks[id, default: []].count < Self.countLimit { ownTasks[id, default: []].insert(startedTask) }
        case .subagentFinished(let id, let runningTasks, let reportsBack):
            listed.remove(id)
            // Without a list there is no telling whether its tasks have ended, and holding a
            // result back for a while is the cheaper mistake.
            let waitingOn = runningTasks.map { ownTasks[id, default: []].intersection($0) } ?? ownTasks[id] ?? []
            ownTasks[id] = waitingOn.isEmpty ? nil : waitingOn
            // A running turn picks the result up itself.
            let awaitsPickup = waitingOn.isEmpty && reportsBack && !isMidTurn
            if awaitsPickup { reporting.insert(id) }
            lastSeen[id] = waitingOn.isEmpty && !awaitsPickup ? nil : now
        case .promptSubmitted:
            for id in reporting { lastSeen[id] = nil }
            forgetGone()
        case .backgroundTasksEnded(let ids):
            for id in ids { lastSeen[id] = nil }
            ownTasks = ownTasks.compactMapValues { own in
                let left = own.subtracting(ids)
                return left.isEmpty ? nil : left
            }
            forgetGone()
        case .launched, .sessionStarted, .startFailed, .processExited, .agentLeft:
            self = SubagentRoster()
        case .turnInterrupted:
            // An interrupt stops the subagents the turn was waiting on, and their stops are not
            // reported. One that runs in the background shows up again with its next tool call.
            self = SubagentRoster()
        case .turnFinished(_, let running, let tasks):
            // Brings back a subagent that expired while it was quiet, and drops one whose stop
            // got lost. The glow is decided on this event, so the roster has to be right here.
            guard let running else { break }
            // Teammates are listed as tasks, idle or not. Only their hooks show which ones work.
            let hasTeam = tasks?.contains { $0.kind == .standing } == true
            // Without the tasks' ids a subagent known to wait on one is taken to still do so.
            if let tasks = tasks?.map(\.id) {
                ownTasks = ownTasks.compactMapValues { own in
                    let left = own.intersection(tasks)
                    return left.isEmpty ? nil : left
                }
            }
            // A waiting subagent keeps its place but not a fresh date. Claude only lists the
            // running ones, so nothing says this one will come back.
            let waiting = lastSeen.filter { (hasTeam || ownTasks[$0.key] != nil) && !running.contains($0.key) }
            lastSeen = Dictionary(running.map { ($0, now) }) { first, _ in first }.merging(waiting) { listed, _ in listed }
            listed = Set(running)
            forgetGone()
        case .turnFailed, .activity, .toolStarted, .toolFinished, .requestClosed, .backgroundTaskStarted, .attentionRequested, .attentionSettled, .attentionReminder, .attentionPrepared, .attentionConfirmed, .backgroundTasksChanged, .backgroundTasksAreServers, .terminalNotification, .bell:
            break
        }
    }
}
