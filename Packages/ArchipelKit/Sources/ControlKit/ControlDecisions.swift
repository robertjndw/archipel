import ArchipelCore
import Foundation

extension ControlResult.SessionInfo.State {
    /// What a session is doing in the words the command uses. A pending question wins over
    /// running subagents, as it does in the sidebar, and a session whose own turn is over while
    /// something it left in the background still works counts as working. A failed turn is
    /// reported until the next prompt, like the warning in the sidebar, and a crash until the
    /// session is started again. For a session on a machine that is away this is what it was last
    /// seen doing.
    public init(_ activity: SessionActivity) {
        if activity.needsUser {
            self = .needsInput
        } else if activity.hasFailed, !activity.showsProgress {
            self = .failed
        } else if activity.isUnfinished {
            self = .working
        } else {
            switch activity.status {
            case .notStarted: self = .notStarted
            case .starting: self = .starting
            case .working: self = .working
            case .needsAttention: self = .needsInput
            case .finished: self = .idle
            case .exited: self = .exited
            }
        }
    }
}

/// What came of starting a session for a command.
public enum SessionStart: Equatable, Sendable {
    /// Nothing to tell yet, or it runs, or it waits for the user.
    case started
    case failed(reason: String)

    /// A session that needs the user, for a sign-in for example, was handed its task and goes on once
    /// they answer.
    public init(_ session: ControlResult.SessionInfo) {
        switch session.state {
        case .failed, .exited: self = session.detail.map { .failed(reason: $0) } ?? .started
        case .notStarted, .starting, .working, .needsInput, .idle: self = .started
        }
    }

    /// What the command answers with, nil when the session started.
    public var error: ControlError? {
        guard case .failed(let reason) = self else { return nil }
        return ControlError("\(reason) Its tab is still open in Archipel, where the user can try again.")
    }
}

/// What stands in the way of removing a worktree from the command line. Removal deletes the
/// folder, so anything that would be lost with it holds the command back unless it says `--force`.
public struct WorktreeRemovalCheck: Sendable {
    public enum Changes: Equatable, Sendable {
        case clean
        case changed(files: Int)
        /// git could not say. Not knowing is no reason to delete, so this refuses like changes do.
        case unknown(reason: String)
    }

    public var changes: Changes
    /// Paths of open files with edits that were not saved.
    public var unsavedFiles: [String]
    /// Titles of sessions that are working, waiting for an answer or still starting.
    public var busySessions: [String]
    /// Titles of sessions on another machine that may be at work, as far as can be told from here.
    public var unseenSessions: [String]
    /// A session's title and what runs in its terminal, for work no hook reports.
    public var runningCommands: [(session: String, command: String)]
    public var activeRuns: Int

    public init(
        changes: Changes = .clean,
        unsavedFiles: [String] = [],
        busySessions: [String] = [],
        unseenSessions: [String] = [],
        runningCommands: [(session: String, command: String)] = [],
        activeRuns: Int = 0
    ) {
        self.changes = changes
        self.unsavedFiles = unsavedFiles
        self.busySessions = busySessions
        self.unseenSessions = unseenSessions
        self.runningCommands = runningCommands
        self.activeRuns = activeRuns
    }

    /// One line per thing found, in the order a person would look into them.
    public var findings: [String] {
        var lines: [String] = []
        switch changes {
        case .clean, .changed(files: ...0): break
        case .changed(let files): lines.append(files == 1 ? "1 file with uncommitted changes" : "\(files) files with uncommitted changes")
        case .unknown(let reason): lines.append("uncommitted changes could not be checked: \(reason)")
        }
        if !unsavedFiles.isEmpty {
            let noun = unsavedFiles.count == 1 ? "file" : "files"
            lines.append("unsaved edits in \(unsavedFiles.count) \(noun): " + unsavedFiles.joined(separator: ", "))
        }
        if !busySessions.isEmpty {
            lines.append("sessions with work in flight: " + busySessions.joined(separator: ", "))
        }
        if !unseenSessions.isEmpty {
            lines.append("sessions that may still be running something on another machine: " + unseenSessions.joined(separator: ", "))
        }
        for running in runningCommands {
            lines.append("\(running.command) is running in \(running.session)")
        }
        if activeRuns > 0 {
            lines.append(activeRuns == 1 ? "an orchestrator run that is still going" : "\(activeRuns) orchestrator runs that are still going")
        }
        return lines
    }

    /// Nil when nothing stands in the way.
    public func refusal(path: String) -> ControlError? {
        let findings = findings
        guard !findings.isEmpty else { return nil }
        return ControlError("Not removing \(path), because it has the following. Pass --force to remove it anyway.", candidates: findings)
    }
}
