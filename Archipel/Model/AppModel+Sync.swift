import ArchipelCore
import Foundation
import GitKit

/// A push, pull or fetch asked for from the Project menu or the palette.
enum SyncAction {
    case push, pull, fetch

    var failureTitle: String {
        switch self {
        case .push: String(localized: "The push failed.")
        case .pull: String(localized: "The pull failed.")
        case .fetch: String(localized: "The fetch failed.")
        }
    }

    var operation: GitOperation {
        switch self {
        case .push: .push
        case .pull: .pull
        case .fetch: .fetch
        }
    }
}

/// Push, pull and fetch without the inspector. Same git calls and the same `GitSyncState` rule as
/// the Changes panel: a push publishes a branch that has no upstream yet, and a pull only
/// fast-forwards. The worktree's `GitWorktreeState` holds the one running operation, so a push from
/// here and one from the panel never overlap and each shows the other's progress.
extension AppModel {
    /// False without git, before the first status read, while anything runs in the worktree, and
    /// when the action could only fail. See `GitSyncState.canPush(from:)` for where this Push
    /// differs from the Changes tab's on purpose.
    func canSync(_ action: SyncAction, _ id: Worktree.ID?) -> Bool {
        guard let id, isGitAvailable, let sync = gitState(for: id)?.syncState else { return false }
        switch action {
        case .pull: return sync.canPull
        case .push: return sync.canPush(from: .command)
        case .fetch: return sync.canFetch
        }
    }

    /// A push publishes a branch that has no upstream yet, and the menu should say so.
    func pushPublishes(_ id: Worktree.ID?) -> Bool {
        guard let id else { return false }
        return gitState(for: id)?.syncState.pushPublishes(from: .command) ?? false
    }

    /// What the menu item says. The ellipsis is there while Publish opens the name sheet first.
    func pushTitle(_ id: Worktree.ID?) -> String {
        guard pushPublishes(id) else { return String(localized: "Push") }
        return needsBranchName(id) ? String(localized: "Publish Branch…") : String(localized: "Publish Branch")
    }

    /// A push of a branch that still has its generated name asks for the real one first, see
    /// `needsBranchName(_:)`, in `window`. The name sheet pushes once it is answered.
    func sync(_ action: SyncAction, worktree id: Worktree.ID, askingIn window: WindowModel) {
        if action == .push, needsBranchName(id) {
            window.requestBranchName(for: id, purpose: .publish)
            return
        }
        let expected = gitState(for: id)?.status.map(GitPushExpectation.init)
        Task { await performSync(action, worktree: id, expecting: expected) }
    }

    /// The push after the name sheet. Past the name check, which has just been answered. The status can
    /// still be the one from before the new name.
    func publishBranch(of id: Worktree.ID) {
        let expected = GitPushExpectation(branch: workspace.worktree(id: id)?.branch, upstream: nil)
        Task { await performSync(.push, worktree: id, expecting: expected) }
    }

    /// Whether a batch over several worktrees includes this one. A batch never opens sheets, so a
    /// branch that still needs a name is left for the user to publish on its own.
    func canSyncInBatch(_ action: SyncAction, _ id: Worktree.ID) -> Bool {
        canSync(action, id) && !(action == .push && needsBranchName(id))
    }

    /// For several worktrees picked in the sidebar. One after the other, since they often share a
    /// repository and git locks its refs while it fetches. The ones that cannot sync are skipped.
    func sync(_ action: SyncAction, worktrees ids: [Worktree.ID]) {
        let ids = ids.filter { canSyncInBatch(action, $0) }
        guard !ids.isEmpty else { return }
        // As they are now. The last ones may wait for a while.
        let expected = ids.map { gitState(for: $0)?.status.map(GitPushExpectation.init) }
        Task {
            for (id, expected) in zip(ids, expected) { await performSync(action, worktree: id, expecting: expected, namingIt: true) }
        }
    }

    private func performSync(_ action: SyncAction, worktree id: Worktree.ID, expecting expected: GitPushExpectation?, namingIt: Bool = false) async {
        guard let worktree = workspace.worktree(id: id), isGitAvailable, let state = gitState(for: id),
              state.begin(action.operation)
        else { return }
        var failure: String?
        do {
            try await state.runTransfer { [git, path = worktree.path] progress in
                switch action {
                case .push: try await git.push(in: path, expecting: expected, progress: progress)
                case .pull: try await git.pull(in: path, progress: progress)
                case .fetch: try await git.fetch(in: path, userInitiated: true, progress: progress)
                }
            }
        } catch is CancellationError {
            // Stopped, or a no to the question whether to sign in at an address.
        } catch {
            failure = error.localizedDescription
        }
        if let failure {
            // In a batch the user has to be told which of the worktrees it was.
            problem = namingIt ? "\(action.failureTitle) \(worktree.displayName): \(failure)" : "\(action.failureTitle) \(failure)"
        }
        // Also after a failure: a rejected push or a refused pull has usually fetched, so the
        // counts moved anyway. A push can have created the pull request's branch on the remote.
        // Before the operation ends, like in the Changes tab, so the action that just ran is not
        // offered again for a moment on the old counts.
        await state.refresh(GitRefreshRequest(readsRemotes: action == .push, pullRequestAge: action == .push ? .zero : nil))
        state.end(action.operation)
    }
}
