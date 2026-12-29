import AgentKit
import ArchipelCore
import Foundation

/// What is kept in memory about the process a session runs. `AppModel.tearDown` drops it as a whole
/// whenever that process goes, for a restart as well, so a property added here needs no cleaning up.
///
/// Nothing in here is observed: agents report several times a second, and every view that reads one
/// session would be drawn again for each of them. What views show has properties of its own in AppModel.
struct SessionProcessState {
    /// One of each kind runs at a time.
    enum Job {
        case terminalEvents
        /// Follows the terminal a chat signs in with.
        case signIn
        /// Finds out what runs in the foreground of a shell.
        case foregroundCheck
        /// Finds out whether cleared progress ended the turn.
        case progressCheck
        /// Looks at the files on the machine after an agent there has reported.
        case remoteLook
    }

    var jobs: [Job: Task<Void, Never>] = [:]
    /// When the terminal last started its program.
    var startedAt: ContinuousClock.Instant?
    /// The terminal's prompt was typed into and not sent since.
    var isPromptHalfTyped = false
    var progressTurn: ProgressTurn?
    /// See AppModel+Interruptions.
    var interruptions = InterruptionWatch()
    /// See AppModel+BackgroundTasks. Nil until the agent has started or listed one.
    var backgroundTasks: BackgroundTaskWatch?

    mutating func cancel(_ job: Job) {
        jobs.removeValue(forKey: job)?.cancel()
    }

    func cancelAll() {
        for job in jobs.values { job.cancel() }
        interruptions.check?.cancel()
        interruptions.promptCheck?.task.cancel()
    }
}

/// What is kept in memory about a session across restarts, until it is closed. Not observed either.
struct SessionState {
    /// Counts the launches asked for. A launch waits for the login PATH, and a restart or Run in that
    /// time asks for another one with a different command; only the latest may start.
    var launchGeneration: Int?
    /// The first message of a session started from an issue, until the agent has it. In memory only:
    /// issue text can be long and private, and a relaunched app must not send it again.
    var initialPrompt: String?
    /// One title request per conversation, or another once a closed session is back; see
    /// `suggestTitle(for:fromPrompt:)`.
    var titleRequest: UUID?
    var promptCacheRead: Task<Void, Never>?

    func cancelAll() {
        promptCacheRead?.cancel()
    }
}
