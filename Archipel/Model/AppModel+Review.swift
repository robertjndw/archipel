import AgentKit
import ArchipelCore
import ChatUI
import EditorUI
import Foundation

/// Text headed for an agent session that could not take input yet: the diff's review comments, or
/// a prompt made elsewhere, such as a pull request's failing checks.
struct PendingReview {
    var payload: Payload
    var requestedAt: ContinuousClock.Instant

    enum Payload {
        /// The worktree whose comments are sent. Read again at delivery, so comments added meanwhile go too.
        case diffComments(root: URL)
        /// Pasted as given. Nothing is kept for it if delivery fails, so its problems say to try again
        /// rather than that anything is waiting.
        case prompt(String, kind: PromptKind)
    }

    /// What a prompt is about, so a failed delivery can name what wasn't sent.
    enum PromptKind {
        /// Failing checks, possibly with review comments.
        case pullRequestFeedback
        /// Review comments alone, sent from the Pull Request tab.
        case reviewThreads
        /// The files that conflict with the base branch, sent from the Pull Request tab or the sidebar.
        case conflicts
    }
}

/// Each message is written out whole for each payload, rather than built from a shared sentence
/// with the subject swapped in, so translators see complete sentences.
extension PendingReview.Payload {
    func notRunningProblem(_ title: String) -> String {
        switch self {
        case .diffComments:
            String(localized: "\(title) isn't running, so the review comments weren't sent. Restart it and try again; your comments are kept.")
        case .prompt(_, .pullRequestFeedback):
            String(localized: "\(title) isn't running, so the CI failures weren't sent. Restart it and try again.")
        case .prompt(_, .reviewThreads):
            String(localized: "\(title) isn't running, so the review comments weren't sent. Restart it and try again.")
        case .prompt(_, .conflicts):
            String(localized: "\(title) isn't running, so the conflicts weren't sent. Restart it and try again.")
        }
    }

    func stoppedProblem(_ title: String) -> String {
        switch self {
        case .diffComments:
            String(localized: "\(title) stopped before the review comments could be sent. Your comments are kept.")
        case .prompt(_, .pullRequestFeedback):
            String(localized: "\(title) stopped before the CI failures could be sent. Restart it and try again.")
        case .prompt(_, .reviewThreads):
            String(localized: "\(title) stopped before the review comments could be sent. Restart it and try again.")
        case .prompt(_, .conflicts):
            String(localized: "\(title) stopped before the conflicts could be sent. Restart it and try again.")
        }
    }

    func noAgentProblem(_ title: String) -> String {
        switch self {
        case .diffComments:
            String(localized: "\(title) is no longer running an agent, so the review comments were not sent. Your comments are kept.")
        case .prompt(_, .pullRequestFeedback):
            String(localized: "\(title) is no longer running an agent, so the CI failures were not sent. Start an agent there and try again.")
        case .prompt(_, .reviewThreads):
            String(localized: "\(title) is no longer running an agent, so the review comments were not sent. Start an agent there and try again.")
        case .prompt(_, .conflicts):
            String(localized: "\(title) is no longer running an agent, so the conflicts were not sent. Start an agent there and try again.")
        }
    }

    func agentLeftProblem(_ title: String, agent: String) -> String {
        switch self {
        case .diffComments:
            String(localized: "\(title) is no longer running \(agent), so the review comments were not sent. Your comments are kept.")
        case .prompt(_, .pullRequestFeedback):
            String(localized: "\(title) is no longer running \(agent), so the CI failures were not sent. Start it and try again.")
        case .prompt(_, .reviewThreads):
            String(localized: "\(title) is no longer running \(agent), so the review comments were not sent. Start it and try again.")
        case .prompt(_, .conflicts):
            String(localized: "\(title) is no longer running \(agent), so the conflicts were not sent. Start it and try again.")
        }
    }

    func waitingForAnswerProblem(_ title: String) -> String {
        switch self {
        case .diffComments:
            String(localized: "\(title) is waiting for you to answer a prompt, so the review comments were not sent. Answer it and send them again; your comments are kept.")
        case .prompt(_, .pullRequestFeedback):
            String(localized: "\(title) is waiting for you to answer a prompt, so the CI failures were not sent. Answer it and try again.")
        case .prompt(_, .reviewThreads):
            String(localized: "\(title) is waiting for you to answer a prompt, so the review comments were not sent. Answer it and try again.")
        case .prompt(_, .conflicts):
            String(localized: "\(title) is waiting for you to answer a prompt, so the conflicts were not sent. Answer it and try again.")
        }
    }

    func notReadyProblem(_ title: String) -> String {
        switch self {
        case .diffComments:
            String(localized: "\(title) didn't get ready for input, so the review comments weren't sent. Your comments are kept.")
        case .prompt(_, .pullRequestFeedback):
            String(localized: "\(title) didn't get ready for input, so the CI failures weren't sent. Try again once it's ready.")
        case .prompt(_, .reviewThreads):
            String(localized: "\(title) didn't get ready for input, so the review comments weren't sent. Try again once it's ready.")
        case .prompt(_, .conflicts):
            String(localized: "\(title) didn't get ready for input, so the conflicts weren't sent. Try again once it's ready.")
        }
    }
}

extension AppModel {
    /// Agents other than Claude are marked started as soon as their terminal exists, while their TUI
    /// is still drawing itself; text pasted then can land in the shell wrapper or be dropped.
    static let reviewSettleTimeForUnhookedAgents = Duration.seconds(2.5)
    /// Claude reports readiness through its SessionStart hook; the pause only covers the gap between
    /// the hook firing and the prompt accepting a paste.
    static let reviewSettleTimeForClaude = Duration.milliseconds(500)
    /// Long enough for a slow first start (Claude can take several seconds), short enough that the user
    /// still connects the message to what they did.
    static let reviewDeliveryTimeout = Duration.seconds(30)

    /// Agent sessions only: a plain shell would run the prompt's lines as commands. A shell tab counts
    /// while Claude runs in it.
    func reviewTargets(in worktree: Worktree) -> [ReviewTarget] {
        worktree.sessions.compactMap { session in
            let agent = effectiveAgent(for: session)
            guard agent.acceptsPrompts else { return nil }
            return ReviewTarget(
                id: session.id,
                title: session.displayTitle,
                symbolName: agent.adapter.symbolName
            )
        }
    }

    /// Pastes every comment of the worktree into the session without pressing Return: the agent may be
    /// mid-turn, and the user should see the prompt before it is sent. A session that is showing a
    /// permission prompt or another menu gets nothing, and the comments are kept.
    func sendReviewComments(in worktreeID: Worktree.ID, to sessionID: Session.ID) {
        guard let worktree = workspace.worktree(id: worktreeID),
              !reviewComments.comments(in: worktree.path).isEmpty
        else { return }
        queueDelivery(.diffComments(root: worktree.path), to: sessionID)
    }

    /// Shows the line a comment is on: in its diff, or in the file once that has no changes left to
    /// show, because the agent committed them.
    func openReviewComment(_ comment: ReviewComment, in worktreeID: Worktree.ID, window: WindowPlace.ID) {
        guard let worktree = workspace.worktree(id: worktreeID) else { return }
        if let status = gitState(for: worktreeID)?.status, comment.side == .new,
           !(comment.staged ? status.staged : status.unstaged).contains(where: { $0.path == comment.path }) {
            let file = worktree.path.appending(path: comment.path, directoryHint: .notDirectory)
            // Asked before opening, as for a link in a terminal.
            EditorReveal.request(file, line: comment.line, column: nil)
            openFile(file, in: worktreeID, window: window, preview: true)
            return
        }
        DiffReveal.request(comment)
        openDiff(path: comment.path, staged: comment.staged, in: worktreeID, window: window, preview: true)
    }

    /// Delivers the payload as soon as the session can take it, or gives up with a problem after
    /// `reviewDeliveryTimeout`. A payload already waiting for the session is replaced. `window` is where
    /// the send was started, for when no window shows the worktree any more; nil for the active one.
    func queueDelivery(_ payload: PendingReview.Payload, to sessionID: Session.ID, window: WindowPlace.ID? = nil) {
        guard let session = workspace.session(id: sessionID) else { return }
        if case .exited = activity(for: sessionID).status {
            problem = payload.notRunningProblem(session.displayTitle)
            return
        }
        let pending = PendingReview(payload: payload, requestedAt: .now)
        ensureLive(sessionID).pendingReview = pending
        // Selecting starts a session that hasn't been shown yet. Do it in the window that has the
        // worktree open, since that's where the user wrote the comments or read the pull request.
        let holder = workspace.worktree(containing: sessionID).flatMap { workspace.window(holding: $0.id) }
        select(session: sessionID, in: holder?.id ?? window ?? activeWindowID)
        deliverPendingReview(to: sessionID)
        if pendingReview(of: sessionID) != nil { scheduleReviewTimeout(for: sessionID, requestedAt: pending.requestedAt) }
    }

    /// Called whenever a session's status changes, which is when a waiting delivery may become possible.
    func sessionStatusChanged(_ id: Session.ID, from old: SessionStatus, to new: SessionStatus) {
        if pendingReview(of: id) != nil {
            // The settle time counts from when the agent reported ready, not from when its terminal was
            // created: Claude's hook fires seconds after launch, by which time a pause measured from the
            // launch would already be used up.
            if old == .starting { ensureLive(id).process.startedAt = .now }
            deliverPendingReview(to: id)
        }
        let endedWork = switch new {
        case .finished: old.isMidTurn
        case .exited: true
        default: false
        }
        // Agents push and open PRs during a turn, so don't wait out the PR cache here.
        if endedWork, let worktree = workspace.worktree(containing: id) {
            refreshGitStatus(of: [worktree.id], lookingUpPullRequests: true, minimumPullRequestAge: .zero)
        }
    }

    func deliverPendingReview(to id: Session.ID) {
        guard let pending = pendingReview(of: id) else { return }
        guard let session = workspace.session(id: id) else {
            live(id)?.pendingReview = nil
            return
        }
        let status = activity(for: id).status
        if case .exited = status {
            live(id)?.pendingReview = nil
            problem = pending.payload.stoppedProblem(session.displayTitle)
            return
        }
        if let chat = chat(of: id) { return deliver(pending, to: chat, of: id) }
        guard let terminal = terminal(of: id), status != .starting, status != .notStarted,
              let startedAt = live(id)?.process.startedAt
        else { return }

        let agent = effectiveAgent(for: session)
        let settle = agent.reportsLifecycleThroughHooks
            ? Self.reviewSettleTimeForClaude : Self.reviewSettleTimeForUnhookedAgents
        let wait = settle - startedAt.duration(to: .now)
        if wait > .zero {
            Task { [weak self] in
                try? await Task.sleep(for: wait)
                // The terminal may have been restarted meanwhile; only the same process counts.
                guard let self, self.terminal(of: id) === terminal else { return }
                self.deliverPendingReview(to: id)
            }
            return
        }

        live(id)?.pendingReview = nil
        guard let text = text(of: pending.payload) else { return }
        // A hand-started Claude can exit or be suspended at any time, and the shell would then run
        // each line of the prompt as a command.
        guard agent.acceptsPrompts, detectedAgentHoldsTerminal(id) else {
            problem = pending.payload.noAgentProblem(session.displayTitle)
            return
        }
        // A menu takes pasted text as key presses: letters and digits pick rows, and the comments
        // would be gone for nothing. The live grid, for the reason given in `answer(_:)`.
        let showsMenu = terminal.readActiveScreenText().map { ApprovalPrompt.trailingMenu(in: $0) != nil } ?? false
        if status == .needsAttention(.permission) || showsMenu {
            problem = pending.payload.waitingForAnswerProblem(session.displayTitle)
            return
        }
        terminal.sendText(text)
        ensureLive(id).process.isPromptHalfTyped = true
        // Only pasted, not submitted: an Esc in the agent would lose them, so they stay restorable.
        if case .diffComments(let root) = pending.payload { reviewComments.markSent(in: root) }
        noteFeedbackDelivery(pending.payload, to: id)
    }

    /// A chat's composer takes the prompt whatever the agent is doing, with no settle time and no
    /// menu to land in. It goes into the draft rather than out, for the same reason it is not sent
    /// with Return in a terminal: the user should see the prompt before it is sent.
    private func deliver(_ pending: PendingReview, to chat: ChatSession, of id: Session.ID) {
        live(id)?.pendingReview = nil
        guard let prompt = text(of: pending.payload) else { return }
        chat.addToDraft(prompt)
        // Restorable for the same reason: a cleared composer would lose them.
        if case .diffComments(let root) = pending.payload { reviewComments.markSent(in: root) }
        noteFeedbackDelivery(pending.payload, to: id)
    }

    private func noteFeedbackDelivery(_ payload: PendingReview.Payload, to id: Session.ID) {
        guard case .prompt = payload, let worktree = workspace.worktree(containing: id) else { return }
        feedbackDeliveries[worktree.id, default: 0] += 1
    }

    /// The text to paste, made at delivery so diff comments written while the session started go
    /// too. Nil when there is nothing left to send, such as comments deleted meanwhile.
    private func text(of payload: PendingReview.Payload) -> String? {
        switch payload {
        case .diffComments(let root):
            let comments = reviewComments.comments(in: root)
            return comments.isEmpty ? nil : ReviewPrompt.text(for: comments)
        case .prompt(let text, _):
            return text.isEmpty ? nil : text
        }
    }

    /// A session that never becomes ready (hooks unavailable, an agent stuck at a login screen) must not
    /// swallow the text silently, nor receive it unexpectedly minutes later.
    private func scheduleReviewTimeout(for id: Session.ID, requestedAt: ContinuousClock.Instant) {
        Task { [weak self] in
            try? await Task.sleep(until: requestedAt.advanced(by: Self.reviewDeliveryTimeout), clock: .continuous)
            guard let self, let pending = self.pendingReview(of: id), pending.requestedAt == requestedAt else { return }
            self.live(id)?.pendingReview = nil
            let title = self.workspace.session(id: id)?.displayTitle ?? String(localized: "The session")
            self.problem = pending.payload.notReadyProblem(title)
        }
    }
}

