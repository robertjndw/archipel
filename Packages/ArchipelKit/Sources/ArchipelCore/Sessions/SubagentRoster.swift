import Foundation

/// The subagents a session has running, from Claude's SubagentStart and SubagentStop hooks.
///
/// Anything still listed when the main turn ends is background work, so the turn end leaves it
/// alone. Stops do get lost (an interrupted turn, say), so entries expire after ten quiet minutes.
/// The app runs a timer for `nextExpiry` because no further hook event may come along to prune
/// them.
///
/// A subagent can be quiet for longer than that and still be running, say while one tool call
/// hangs or it waits on a subagent of its own. Claude lists its running subagents when a turn
/// ends, and that list then replaces the roster.
///
/// A subagent that has only a background shell left to wait for stops, and Claude starts it
/// again under the same id when the shell ends. Until then Claude has reported its stop and does
/// not list it as running, but its result is still to come. So it stays on the roster while a
/// task it started is still listed. It expires like any other entry, because a subagent that
/// left a dev server behind when it ended looks the same.
public struct SubagentRoster: Equatable, Sendable {
    private var lastSeen: [String: Date] = [:]
    /// The background tasks each subagent started and that were running when last heard of.
    private var ownTasks: [String: Set<String>] = [:]

    static let quietLimit: TimeInterval = 10 * 60
    /// Far more than any session has. The ids come from outside, on another machine from someone
    /// who may want them to pile up.
    static let countLimit = 1000

    public init() {}

    public var count: Int { lastSeen.count }

    /// When the quietest entry runs out, or nil when nothing is running.
    public var nextExpiry: Date? {
        lastSeen.values.min().map { $0 + Self.quietLimit }
    }

    mutating func expire(at now: Date) {
        lastSeen = lastSeen.filter { now.timeIntervalSince($0.value) < Self.quietLimit }
        ownTasks = ownTasks.filter { lastSeen[$0.key] != nil }
    }

    mutating func apply(_ event: AgentEvent, at now: Date) {
        expire(at: now)
        switch event {
        case .subagentStarted(let id):
            guard lastSeen[id] != nil || count < Self.countLimit else { break }
            lastSeen[id] = now
        case .subagentActivity(let id, let startedTask):
            guard lastSeen[id] != nil || count < Self.countLimit else { break }
            lastSeen[id] = now
            if let startedTask, ownTasks[id, default: []].count < Self.countLimit { ownTasks[id, default: []].insert(startedTask) }
        case .subagentFinished(let id, let runningTasks):
            // Without a list there is no telling whether its tasks have ended, and holding a
            // result back for a while is the cheaper mistake.
            let waitingOn = runningTasks.map { ownTasks[id, default: []].intersection($0) } ?? ownTasks[id] ?? []
            ownTasks[id] = waitingOn.isEmpty ? nil : waitingOn
            lastSeen[id] = waitingOn.isEmpty ? nil : now
        case .launched, .sessionStarted, .processExited, .agentLeft:
            lastSeen = [:]
            ownTasks = [:]
        case .turnInterrupted:
            // An interrupt stops the subagents the turn was waiting on, and their stops are not
            // reported. One that runs in the background shows up again with its next tool call.
            lastSeen = [:]
            ownTasks = [:]
        case .turnFinished(_, _, let running, let tasks):
            // Brings back a subagent that expired while it was quiet, and drops one whose stop
            // got lost. The glow is decided on this event, so the roster has to be right here.
            guard let running else { break }
            // Without the tasks' ids a subagent known to wait on one is taken to still do so.
            if let tasks {
                ownTasks = ownTasks.compactMapValues { own in
                    let left = own.intersection(tasks)
                    return left.isEmpty ? nil : left
                }
            }
            // A waiting subagent keeps its place but not a fresh date. Claude only lists the
            // running ones, so nothing says this one will come back.
            let waiting = lastSeen.filter { ownTasks[$0.key] != nil && !running.contains($0.key) }
            lastSeen = Dictionary(running.map { ($0, now) }) { first, _ in first }.merging(waiting) { listed, _ in listed }
            ownTasks = ownTasks.filter { lastSeen[$0.key] != nil }
        case .promptSubmitted, .activity, .attentionRequested, .attentionReminder, .attentionPrepared, .attentionConfirmed, .backgroundTasksChanged, .terminalNotification, .bell:
            break
        }
    }
}
