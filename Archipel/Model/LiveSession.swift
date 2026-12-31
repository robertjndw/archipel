import AgentKit
import ArchipelCore
import ChatUI
import Foundation
import Observation
import TerminalKit

/// What is kept in memory about one session, from the first time there is something to keep until the
/// session is closed. See `AppModel.liveSessions`.
///
/// Whatever has to be gone after a restart as well belongs in `process`. Values need no cleaning up in
/// `AppModel.tearDown`, but a task has to be cancelled in `cancelAll()` here or in SessionProcess.
///
/// A session's activity is not in here: orchestrator runs have one too, and what needs the user is
/// worked out from all of them together. See `AppModel.activities`.
@Observable
final class LiveSession {
    /// Replaced as a whole when the session restarts.
    private(set) var process = SessionProcess()

    /// The script it runs instead of its agent. Not persisted, unlike `Session.script`: after a
    /// relaunch a script tab is a plain shell until the user runs the script again, so a setup script
    /// or dev server never starts by itself.
    var script: ScriptRun?
    /// Review comments or a prompt waiting for the session to be ready for input. Observed for
    /// `isSendingPullRequestFeedback(in:)`.
    var pendingReview: PendingReview?
    /// How full Claude's context window is, and when its prompt cache goes cold. Only in memory:
    /// Claude sends the context again as soon as a resumed session draws its status line.
    /// See AppModel+Context.
    var context: SessionContext?
    var promptCache: PromptCacheState?

    /// Counts the launches asked for. A launch waits for the login PATH, and a restart or Run in that
    /// time asks for another one with a different command; only the latest may start. Numbers are never
    /// reused, or a launch from before the tab was closed could start after undoing the close.
    @ObservationIgnored var launchGeneration: Int?
    /// The first message of a session started from an issue, until the agent has it. A relaunched app must
    /// not send it by itself, so if the chat closes or the app quits first, it becomes a draft.
    @ObservationIgnored var initialPrompt: String?
    /// One title request per conversation, or another once a closed session is back; see
    /// `suggestTitle(for:fromPrompt:)`.
    @ObservationIgnored var titleRequest: UUID?
    @ObservationIgnored var promptCacheRead: Task<Void, Never>?

    /// Forgets the process and returns what there was of it, for the caller to end.
    func endProcess() -> SessionProcess {
        let ended = process
        process = SessionProcess()
        ended.cancelAll()
        return ended
    }

    /// For closing the session. The process has ended by then.
    func cancelAll() {
        promptCacheRead?.cancel()
    }
}

/// What is kept in memory about the process a session runs, whether in a terminal or behind a chat.
@Observable
final class SessionProcess {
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

    var terminal: TerminalSession?
    /// Set from the moment a chat's launch starts. One that failed or ended stays, since its view is
    /// where the user reads why and tries again. See AppModel+Chat.
    var chat: ChatSession?
    /// The chat's terminal sign-in, shown in the chat's place until it ends. See AppModel+SignIn.
    var signIn: SignInRun?
    var launchFailure: String?
    /// Set for a session on another machine that has a terminal or a chat here.
    var remote: RemoteSessionState?
    /// An agent the user started by hand in a shell tab. See AppModel+DetectedAgents.
    var runtimeAgent: RuntimeAgentState?
    /// The model Claude reports. Kept apart from the context because the status line names it before
    /// the first reply and keeps naming it after /clear.
    var reportedModel: String?
    /// The model the arguments of a terminal launch picked, for the time before the agent reports one
    /// and for agents that never do. Recorded at launch so a later change of the default preset does
    /// not rename a tab that is still running on the old one.
    var launchedModel: String?

    // Not observed from here on: agents report several times a second, and no view shows any of it.

    @ObservationIgnored var jobs: [Job: Task<Void, Never>] = [:]
    /// When the terminal last started its program.
    @ObservationIgnored var startedAt: ContinuousClock.Instant?
    /// The terminal's prompt was typed into and not sent since.
    @ObservationIgnored var isPromptHalfTyped = false
    @ObservationIgnored var progressTurn: ProgressTurn?
    /// See AppModel+Interruptions.
    @ObservationIgnored var interruptions = InterruptionWatch()
    /// See AppModel+BackgroundTasks. Nil until the agent has started or listed one.
    @ObservationIgnored var backgroundTasks: BackgroundTaskWatch?

    func cancel(_ job: Job) {
        jobs.removeValue(forKey: job)?.cancel()
    }

    fileprivate func cancelAll() {
        for job in jobs.values { job.cancel() }
        interruptions.check?.cancel()
        interruptions.promptCheck?.task.cancel()
        interruptions.callCheck?.cancel()
    }
}

/// These read nil for a session that has no `LiveSession` yet, and never make one, so views can call them.
extension AppModel {
    func live(_ id: Session.ID) -> LiveSession? { liveSessions[id] }

    func terminal(of id: Session.ID) -> TerminalSession? { live(id)?.process.terminal }
    func chat(of id: Session.ID) -> ChatSession? { live(id)?.process.chat }
    func signIn(of id: Session.ID) -> SignInRun? { live(id)?.process.signIn }
    func launchFailure(of id: Session.ID) -> String? { live(id)?.process.launchFailure }
    func remote(of id: Session.ID) -> RemoteSessionState? { live(id)?.process.remote }
    func runtimeAgent(of id: Session.ID) -> RuntimeAgentState? { live(id)?.process.runtimeAgent }
    func script(of id: Session.ID) -> ScriptRun? { live(id)?.script }
    func pendingReview(of id: Session.ID) -> PendingReview? { live(id)?.pendingReview }
    func context(of id: Session.ID) -> SessionContext? { live(id)?.context }
    func promptCache(of id: Session.ID) -> PromptCacheState? { live(id)?.promptCache }

    /// Every session whose process has `part`, along with it. A view that calls this is drawn again
    /// for changes of that part only.
    func sessions<Part>(with part: KeyPath<SessionProcess, Part?>) -> [(id: Session.ID, part: Part)] {
        liveSessions.compactMap { id, session in session.process[keyPath: part].map { (id, $0) } }
    }
}
