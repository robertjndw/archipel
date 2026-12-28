import AgentKit
import ArchipelCore
import Foundation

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
        guard interruptionWatches[id]?.check == nil else {
            // The line this cue announces may land after the running check's last look.
            interruptionWatches[id]?.cueDuringCheck = true
            return
        }
        interruptionWatches[id, default: InterruptionWatch()].check = Task { [weak self] in
            var delays = Self.interruptionCheckDelays
            while !delays.isEmpty {
                for delay in delays {
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled, let self else { return }
                    if await self.settleInterruption(of: id) {
                        self.interruptionWatches[id]?.cueDuringCheck = false
                        self.interruptionWatches[id]?.check = nil
                        return
                    }
                }
                guard !Task.isCancelled, let self else { return }
                // Titles and progress keep coming during a turn, so a working session settles
                // into one look per follow-up delay, and most of those find the file unchanged.
                let cued = self.interruptionWatches[id]?.cueDuringCheck == true
                self.interruptionWatches[id]?.cueDuringCheck = false
                delays = cued ? [Self.interruptionFollowUpDelay] : []
            }
            self?.interruptionWatches[id]?.check = nil
        }
    }

    func forgetInterruptions(of id: Session.ID) {
        let watch = interruptionWatches.removeValue(forKey: id)
        watch?.check?.cancel()
        watch?.promptCheck?.task.cancel()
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
        let running = interruptionWatches[id]?.promptCheck
        running?.task.cancel()
        interruptionWatches[id]?.promptCheck = nil
        guard key != .none, isAskingInTerminal(id), let terminal = terminals[id],
              let menu = running?.menu ?? terminal.readActiveScreenText().flatMap(ApprovalPrompt.trailingMenu)
        else { return }
        // Esc drops the turn, and the text typed right after it doesn't bring it back.
        let isDismissal = key == .dismisses || running?.isDismissal == true
        let delay = terminal.isRemote ? Self.remotePromptCheckDelay : Self.promptCheckDelay
        let task = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.interruptionWatches[id]?.promptCheck = nil
            guard self.isAskingInTerminal(id), self.terminals[id] === terminal, let screen = terminal.readActiveScreenText(),
                  ApprovalPrompt.hasLeft(menu, screen: screen)
            else { return }
            self.promptLeftScreen(of: id, isDismissal: isDismissal)
            // A denial can end the turn, which only the transcript says.
            self.checkForInterruptionSoon(id)
        }
        interruptionWatches[id, default: InterruptionWatch()].promptCheck = PromptCheck(menu: menu, isDismissal: isDismissal, task: task)
    }

    /// Only for an agent that draws its approvals as a menu the app can read. Without hooks, looking
    /// at the request already counts as dealing with it.
    private func isAskingInTerminal(_ id: Session.ID) -> Bool {
        guard activity(for: id).status == .needsAttention(.permission), chats[id] == nil, let agent = effectiveAgent(for: id) else { return false }
        return agent.reportsLifecycleThroughHooks && agent.adapter.capabilities.answersApprovalsInTerminal
    }

    /// Only an agent with a transcript the app can read: its hooks and status line are what tell the
    /// app where the transcript is.
    private func mayBeInterrupted(_ id: Session.ID) -> Bool {
        guard transcriptReader(for: id) != nil, interruptionWatches[id]?.transcriptPath != nil else { return false }
        return activity(for: id).status.isMidTurn
    }

    /// True when there is nothing left to look for.
    private func settleInterruption(of id: Session.ID) async -> Bool {
        guard mayBeInterrupted(id), let path = interruptionWatches[id]?.transcriptPath, let reader = transcriptReader(for: id)
        else { return true }
        let lastStamp = interruptionWatches[id]?.lastLook.flatMap { $0.path == path ? $0.stamp : nil }
        let look = await Task.detached(priority: .utility) {
            reader.lookForInterruption(at: URL(fileURLWithPath: path), since: lastStamp)
        }.value
        // The turn may have ended or the conversation changed while the file was read.
        guard !Task.isCancelled, mayBeInterrupted(id), interruptionWatches[id]?.transcriptPath == path else { return true }
        // An unchanged file ends on what the last look already weighed: nothing, an interruption
        // that was acted on, or one older than the turn, which only gets older.
        guard case .read(let found, let stamp) = look else { return false }
        interruptionWatches[id]?.lastLook = stamp.map { (path: path, stamp: $0) }
        guard let found, found.id != interruptionWatches[id]?.handledID else { return false }
        // Only an interruption of the turn the hooks reported counts. A resumed conversation can
        // end on an old one, and a prompt typed right after one reaches the hooks before it
        // reaches the transcript.
        guard let lastEvent = interruptionWatches[id]?.lastEventAt,
              found.date >= lastEvent.addingTimeInterval(-Self.interruptionTolerance)
        else { return false }
        interruptionWatches[id, default: InterruptionWatch()].handledID = found.id
        apply(found.event, to: id)
        return true
    }
}
