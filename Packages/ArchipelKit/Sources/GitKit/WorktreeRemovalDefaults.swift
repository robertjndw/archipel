/// What the remove sheets have ticked before the user chose anything. A worktree is mostly removed
/// after its pull request was merged, when neither the folder nor the branch is needed any more.
public struct WorktreeRemovalDefaults: Equatable, Sendable {
    public var deleteFolder: Bool
    public var deleteBranch: Bool

    public static let keepEverything = WorktreeRemovalDefaults(deleteFolder: false, deleteBranch: false)

    public init(deleteFolder: Bool, deleteBranch: Bool) {
        self.deleteFolder = deleteFolder
        self.deleteBranch = deleteBranch
    }

    /// - Parameters:
    ///   - changedFiles: Uncommitted changes in the folder; nil while that is not known.
    ///   - isBusy: An agent is at work in the worktree.
    ///   - isPlaceholderBranch: The branch still has the name the app made up for it.
    public init(pullRequest: GitPullRequest.State?, changedFiles: Int?, isBusy: Bool, isPlaceholderBranch: Bool) {
        let isMerged = pullRequest == .merged
        // A default must not cost work, so uncommitted changes, a busy agent or a count that is
        // not in yet leave the folder alone. So does a closed pull request: the work was dropped
        // there, which does not make it safe anywhere else.
        deleteFolder = isMerged && changedFiles == 0 && !isBusy
        // The branch can only go together with the folder, so this is what its box shows once
        // the folder is ticked. Nobody picked a generated name, so that branch is rarely worth
        // keeping either. Git still keeps a branch with commits that are neither merged nor part
        // of the merged pull request.
        deleteBranch = isMerged || isPlaceholderBranch
    }
}
