import Foundation

/// The glow a worktree plays when one of its sessions changes state, colored by what happened. The
/// app holds it back while it is in the background, where nobody would see it.
/// Cases are declared from least to most urgent, so several changes while the app was away can
/// play as one glow: `max()` of them is the one that most needs you.
public enum StatusPulse: Comparable, Sendable {
    case finished
    case failed
    case needsInput

    /// Nil for changes that are not worth drawing the eye to.
    public static func kind(from old: SessionStatus, to new: SessionStatus) -> StatusPulse? {
        switch new {
        case .finished:
            // A session that merely became ready after launching is not a result.
            old.isMidTurn ? .finished : nil
        case .needsAttention:
            // A request that only changes its reason is still the same request.
            old.needsUser ? nil : .needsInput
        case .exited(let code):
            code == 0 ? nil : .failed
        case .notStarted, .starting, .working:
            nil
        }
    }

    /// Requests and failures glow right away. A finished turn waits until nothing in the worktree
    /// is running, otherwise it calls you back while subagents or another tab are still going.
    ///
    /// A background subagent finishing doesn't glow by itself. Claude hands its result back to the
    /// main agent, which usually keeps going, and that turn glows when it ends.
    ///
    /// A held result also glows when the last task it waited for turns out to be a server or was
    /// stopped, because no later turn will announce it. `isOver` marks a stop, which also counts
    /// for subagents.
    ///
    /// `siblings` are the worktree's other sessions, which this change did not touch.
    /// `releasesSibling` says one of them has a result that was held back and never glowed.
    public static func kind(
        from before: SessionActivity,
        to after: SessionActivity,
        siblings: some Sequence<SessionActivity>,
        releasesSibling: Bool = false,
        isOver: Bool = false
    ) -> StatusPulse? {
        if after.failedTurn {
            // A start that fails again after the user tried it once more is a failure of its own.
            let failsAgain = after.failedStart && after.unread && !before.unread
            return before.failedTurn && !failsAgain ? nil : .failed
        }
        // An exit that leaves nothing to look at, as when the user left a shell.
        if case .exited = after.status, !after.unread { return nil }
        let releasesResult = (before.awaitsTasks || (isOver && before.isUnfinished && before.completedTurn)) && after.status == .finished && after.completedTurn
        guard let kind = kind(from: before.status, to: after.status) ?? (releasesResult ? .finished : nil) else { return nil }
        guard kind == .finished else { return kind }
        // A turn the user stopped has no result of its own.
        guard after.completedTurn || releasesSibling else { return nil }
        return after.isUnfinished || siblings.contains(where: \.isBusy) ? nil : .finished
    }
}
