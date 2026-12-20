import Foundation

/// The text sent to an agent to resolve a change request's conflicts with its base branch. Not
/// localized: it is written for the agent, like `CIFailurePrompt`.
public enum ConflictPrompt {
    /// How the branch takes in the base.
    public enum Strategy: String, CaseIterable, Sendable {
        /// One merge commit on top, which is what the host's own "Update branch" does.
        case merge
        /// The branch's commits replayed onto the base. Rewrites history, so the push is forced.
        case rebase
    }

    /// `conflicts` nil means the checkout could not be asked, for example without a connection.
    /// The agent is then told the base branch only and finds the files itself.
    ///
    /// `instructions` are the user's own words for resolving conflicts. They close the prompt,
    /// where agents weigh them most.
    public static func text(
        request: GitPullRequest, conflicts: BranchConflicts?, strategy: Strategy = .merge, instructions: String? = nil
    ) -> String {
        let name = "\(request.host.changeRequestNoun) \(request.displayNumber)"
        let branch = conflicts?.branch ?? request.baseBranch
        let remote = conflicts?.remote ?? "origin"
        let base = branch.map { "\(remote)/\($0)" }
        let subject = name.prefix(1).uppercased() + name.dropFirst()
        var lines: [String] = []
        lines.append(
            branch.map { "\(subject) has conflicts with \($0), so it can't be merged. Please resolve them." }
                ?? "\(subject) has conflicts with its base branch, so it can't be merged. Please resolve them."
        )
        lines.append("")
        let fetch = branch.map { "`git fetch \(remote) \($0)`" } ?? "fetching it"
        let target = base ?? "the base branch"
        switch strategy {
        case .merge:
            lines.append("Merge \(target) into this branch (\(fetch), then `git merge \(target)`) and commit the merge once every conflict is resolved.")
        case .rebase:
            lines.append("Rebase this branch onto \(target) (\(fetch), then `git rebase \(target)`), resolving the conflicts of each commit as it is replayed. The rebase rewrites the branch, so a later push needs `git push --force-with-lease`.")
        }
        lines.append("Commit or stash uncommitted changes first. Read both sides of each conflict and keep what both were meant to do: don't drop the changes from \(branch ?? "the base branch") to make a conflict go away. Then make sure the project still builds and its tests pass.")

        if let conflicts {
            lines.append("")
            if conflicts.files.isEmpty {
                lines.append("This checkout merges with \(conflicts.ref) without conflicts, so it probably isn't at the \(request.host.changeRequestNoun)'s latest commit. Compare it with the pushed branch first.")
            } else {
                lines.append(conflicts.files.count == 1 ? "Conflicting file:" : "Conflicting files:")
                lines += conflicts.files.prefix(maxFiles).map { "- \($0)" }
                if conflicts.files.count > maxFiles { lines.append("- and \(conflicts.files.count - maxFiles) more") }
            }
        }
        if let instructions = instructions?.trimmingCharacters(in: .whitespacesAndNewlines), !instructions.isEmpty {
            lines.append("")
            lines.append(instructions)
        }
        return lines.joined(separator: "\n")
    }

    /// A conflict across a generated folder can name thousands of files, which would crowd the
    /// instructions out of the prompt. The agent sees them all once it merges.
    static let maxFiles = 60
}
