import AgentKit
import ArchipelCore
import Foundation
import TerminalKit

/// What is known about the turns of one session that may have ended without a hook saying so.
struct InterruptionWatch {
    /// When the main agent's hooks last reported something.
    var lastEventAt: Date?
    /// The transcript entry of the interruption that was already acted on.
    var handledID: String?
    var check: Task<Void, Never>?
    /// A cue came in while `check` was running, too late for the looks it had left to be sure
    /// of seeing what the cue was about.
    var cueDuringCheck = false
    var promptCheck: PromptCheck?
    /// See `checkForAnswerSoon(_:afterCallIn:)`.
    var callCheck: Task<Void, Never>?
    /// Where the agent writes the conversation, from the first hook or status line that says so.
    /// Kept apart from the context window, which is unknown until the first reply.
    var transcriptPath: String?
    /// The transcript as it was at the last look that got an answer, so one that has not been
    /// written to since is not read again.
    var lastLook: (path: String, stamp: TranscriptStamp)?
}

/// A look at the terminal shortly after a key was pressed while a prompt was up.
struct PromptCheck {
    /// The prompt's choices before the first key.
    var menu: [ApprovalPrompt.Option]
    /// One of the keys was Esc or Control-C.
    var isDismissal: Bool
    var task: Task<Void, Never>
}

/// No hook that can be relied on runs when the user stops a turn with Esc or dismisses a permission
/// prompt, nor when a turn of Codex ends in an error, so nothing would ever take the session out of
/// "working" or "waiting for you": Stay Awake stays on, quitting asks, and the worktree's other
/// results are held back. Both agents do write how the turn ended to their transcript then, and they
/// redraw the status line, retitle the terminal or clear its progress around that moment. Those, and
/// the key that stops a turn, are the cue to read the transcript.
/// Nothing is polled: the only timer is the few seconds of looks that follow a cue. And a turn
/// is never given up on for being quiet, since a long tool call writes no such line.
extension AppModel {
    /// The first look comes shortly after the cue, the second covers a cue that came before the
    /// line was written.
    private static let interruptionCheckDelays: [Duration] = [.seconds(1), .seconds(3)]
    /// How long after its last look a check looks once more, when a cue came in meanwhile.
    private static let interruptionFollowUpDelay: Duration = .seconds(3)
    /// A hook can still be on its way when the interruption is written. Anything later than this
    /// means the conversation went on after it.
    private static let interruptionTolerance: TimeInterval = 2

    func checkForInterruptionSoon(_ id: Session.ID) {
        guard mayBeInterrupted(id) else { return }
        guard live(id)?.process.interruptions.check == nil else {
            // The line this cue announces may land after the running check's last look.
            live(id)?.process.interruptions.cueDuringCheck = true
            return
        }
        ensureLive(id).process.interruptions.check = Task { [weak self] in
            var delays = Self.interruptionCheckDelays
            while !delays.isEmpty {
                for delay in delays {
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled, let self else { return }
                    if await self.settleInterruption(of: id) {
                        self.live(id)?.process.interruptions.cueDuringCheck = false
                        self.live(id)?.process.interruptions.check = nil
                        return
                    }
                }
                guard !Task.isCancelled, let self else { return }
                // Titles and progress keep coming during a turn, so a working session settles
                // into one look per follow-up delay, and most of those find the file unchanged.
                let cued = self.live(id)?.process.interruptions.cueDuringCheck == true
                self.live(id)?.process.interruptions.cueDuringCheck = false
                delays = cued ? [Self.interruptionFollowUpDelay] : []
            }
            self?.live(id)?.process.interruptions.check = nil
        }
    }

    /// Agents redraw within a frame or two of a key. A prompt that follows the answered one may take
    /// longer, but its own hook announces it.
    private static let promptCheckDelay: Duration = .milliseconds(500)
    /// From another machine the new screen first has to get here.
    private static let remotePromptCheckDelay: Duration = .seconds(1)

    /// The user pressed a key in the session's terminal. No hook says that a request was approved:
    /// the next one comes when the command has ended, which can be a long build. So the screen is read
    /// before the first and after the last of a row of keys, to see whether the prompt is gone. One
    /// that could not be made out before the key says nothing by not being there after it.
    func checkForAnswerSoon(_ id: Session.ID, after key: PromptKeyEffect) {
        let running = live(id)?.process.interruptions.promptCheck
        running?.task.cancel()
        live(id)?.process.interruptions.promptCheck = nil
        guard key != .none, isAskingInTerminal(id), let terminal = terminal(of: id),
              let menu = running?.menu ?? terminal.readActiveScreenText().flatMap(ApprovalPrompt.trailingMenu)
        else { return }
        // Esc drops the turn, and the text typed right after it doesn't bring it back.
        let isDismissal = key == .dismisses || running?.isDismissal == true
        let delay = terminal.isRemote ? Self.remotePromptCheckDelay : Self.promptCheckDelay
        let task = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.live(id)?.process.interruptions.promptCheck = nil
            guard self.isAskingInTerminal(id), self.terminal(of: id) === terminal, let screen = terminal.readActiveScreenText(),
                  ApprovalPrompt.hasLeft(menu, screen: screen)
            else { return }
            self.promptLeftScreen(of: id, isDismissal: isDismissal)
            // A denial can end the turn, which only the transcript says.
            self.checkForInterruptionSoon(id)
        }
        ensureLive(id).process.interruptions.promptCheck = PromptCheck(menu: menu, isDismissal: isDismissal, task: task)
    }

    /// The agent reported a tool call while a request waits. Either the call runs beside the one that
    /// asks, or the user turned the request down, which no hook reports. Only the screen can tell: if it
    /// shows no menu, now and a moment later, nothing waits.
    func checkForAnswerSoon(_ id: Session.ID, afterCallIn event: AgentEvent) {
        guard activity(for: id).mayHaveBeenAnswered(before: event), readsMenus(of: id), live(id)?.process.interruptions.callCheck == nil,
              let terminal = terminal(of: id), Self.showsNoMenu(terminal)
        else { return }
        let requests = activity(for: id).pendingRequests
        let delay = terminal.isRemote ? Self.remotePromptCheckDelay : Self.promptCheckDelay
        ensureLive(id).process.interruptions.callCheck = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            live(id)?.process.interruptions.callCheck = nil
            // The prompt of a request that came in meanwhile may not be drawn yet.
            guard activity(for: id).needsUser, activity(for: id).pendingRequests == requests, self.terminal(of: id) === terminal, Self.showsNoMenu(terminal)
            else { return }
            promptLeftScreen(of: id, isDismissal: false)
        }
    }

    /// False when the screen can't be read.
    private static func showsNoMenu(_ terminal: TerminalSession) -> Bool {
        terminal.readActiveScreenText().map { ApprovalPrompt.trailingMenu(in: $0) == nil } ?? false
    }

    private func isAskingInTerminal(_ id: Session.ID) -> Bool {
        activity(for: id).status == .needsAttention(.permission) && readsMenus(of: id)
    }

    /// Only for an agent that draws its approvals as a menu the app can read. Without hooks, looking
    /// at the request already counts as dealing with it.
    private func readsMenus(of id: Session.ID) -> Bool {
        guard chat(of: id) == nil, let agent = effectiveAgent(for: id) else { return false }
        return agent.reportsLifecycleThroughHooks && agent.adapter.capabilities.answersApprovalsInTerminal
    }

    /// Only an agent with a transcript the app can read: its hooks and status line are what tell the
    /// app where the transcript is.
    private func mayBeInterrupted(_ id: Session.ID) -> Bool {
        guard transcriptReader(for: id) != nil, live(id)?.process.interruptions.transcriptPath != nil else { return false }
        return activity(for: id).status.isMidTurn
    }

    /// True when there is nothing left to look for.
    private func settleInterruption(of id: Session.ID) async -> Bool {
        guard mayBeInterrupted(id), let path = live(id)?.process.interruptions.transcriptPath, let reader = transcriptReader(for: id)
        else { return true }
        let lastStamp = live(id)?.process.interruptions.lastLook.flatMap { $0.path == path ? $0.stamp : nil }
        let look = await Task.detached(priority: .utility) {
            reader.lookForInterruption(at: URL(fileURLWithPath: path), since: lastStamp)
        }.value
        // The turn may have ended or the conversation changed while the file was read.
        guard !Task.isCancelled, mayBeInterrupted(id), live(id)?.process.interruptions.transcriptPath == path else { return true }
        // An unchanged file ends on what the last look already weighed: nothing, an interruption
        // that was acted on, or one older than the turn, which only gets older.
        guard case .read(let found, let stamp) = look else { return false }
        live(id)?.process.interruptions.lastLook = stamp.map { (path: path, stamp: $0) }
        guard let found, found.id != live(id)?.process.interruptions.handledID else { return false }
        // Only an interruption of the turn the hooks reported counts. A resumed conversation can
        // end on an old one, and a prompt typed right after one reaches the hooks before it
        // reaches the transcript.
        guard let lastEvent = live(id)?.process.interruptions.lastEventAt,
              found.date >= lastEvent.addingTimeInterval(-Self.interruptionTolerance)
        else { return false }
        ensureLive(id).process.interruptions.handledID = found.id
        apply(found.event, to: id)
        return true
    }
}
