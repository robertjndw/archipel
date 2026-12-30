/// What stopping sessions and runs would cut short, for everything that stops more than one tab:
/// archiving, removing a worktree or project, deleting an island. It counts what closing each tab
/// would ask about, which is more than the status shows: a dev server in a shell, a turn no hook
/// reported, or a session on a machine that is out of reach.
public struct OngoingWork: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case agent
        /// By the name to show for it, see `UnreportedWork`.
        case command(String)
        /// On another machine, and maybe at work: last seen so before that was lost, or a shell that was used.
        case unseen
    }

    /// The busy sessions, by title.
    public private(set) var sessions: [(title: String, kind: Kind)] = []
    public private(set) var runs = 0
    /// Runs with nothing at work: paused, or waiting for the user. Taking their worktree away still
    /// cuts them short.
    public private(set) var restingRuns = 0

    public init() {}

    public static func == (lhs: OngoingWork, rhs: OngoingWork) -> Bool {
        lhs.runs == rhs.runs && lhs.restingRuns == rhs.restingRuns && lhs.sessions.elementsEqual(rhs.sessions) { $0 == $1 }
    }

    /// - Parameters:
    ///   - foregroundCommand: Only asked when the activity accounts for nothing, since it reads the
    ///     process table.
    public mutating func addSession(
        titled title: String, activity: SessionActivity, foregroundCommand: () -> String?, isUnseenAtWork: () -> Bool
    ) {
        if activity.hasWorkInFlight {
            sessions.append((title, activity.isOutOfTouch ? .unseen : .agent))
        } else if let command = foregroundCommand() {
            sessions.append((title, .command(command)))
        } else if isUnseenAtWork() {
            sessions.append((title, .unseen))
        }
    }

    /// A run counts as one, however many agents it has going: it is one thing to interrupt.
    public mutating func addRun(isActive: Bool, isAtWork: Bool = true) {
        guard isActive else { return }
        if isAtWork { runs += 1 } else { restingRuns += 1 }
    }

    public mutating func add(_ other: OngoingWork) {
        sessions += other.sessions
        runs += other.runs
        restingRuns += other.restingRuns
    }

    public var isEmpty: Bool { sessions.isEmpty && runs == 0 && restingRuns == 0 }

    public var agents: Int { sessions.count { $0.kind == .agent } + runs }

    /// Each name once: two tabs running the same thing read as one.
    public var commands: [String] {
        var seen = Set<String>()
        return sessions.compactMap { if case .command(let name) = $0.kind, seen.insert(name).inserted { name } else { nil } }
    }

    public var unseen: Int { sessions.count { $0.kind == .unseen } }
}
