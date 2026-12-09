import Foundation
import GitKit
import SuggestionKit

extension AppModel {
    /// Bytes of diff handed to the suggester. Generous on purpose: the suggester cuts to what the
    /// provider takes, and a provider with more room should get more of the change.
    static let suggestionDiffBytes = 40_000

    /// A commit message for what the Changes tab would commit now. `staged` is true when it would
    /// take only the index, false for Commit All, which also takes unstaged and untracked files.
    /// Nil when the feature is off, the repository cannot be read or the model has nothing to say.
    func suggestCommitMessage(root: URL, staged: Bool) async -> String? {
        guard let suggester = suggester(for: .commitMessages), isGitAvailable else { return nil }
        let git = git
        let context: CommitMessageContext
        do {
            let status = try await git.status(in: root)
            var files = status.staged.map(\.path)
            if !staged {
                for path in status.unstaged.map(\.path) where !files.contains(path) { files.append(path) }
            }
            context = CommitMessageContext(
                changedFiles: files,
                diff: try await git.diffText(staged: staged, maxBytes: Self.suggestionDiffBytes, in: root),
                recentSubjects: try await git.recentSubjects(count: 8, in: root),
                branchName: status.branch ?? ""
            )
        } catch {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        return await suggester.commitMessage(context)
    }
}
