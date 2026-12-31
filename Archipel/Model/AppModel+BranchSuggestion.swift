import ArchipelCore
import Foundation
import GitKit
import SuggestionKit

extension AppModel {
    /// Whether to suggest a name before the user asks for one. Only with Apple Intelligence, where the
    /// changes it reads stay on this Mac.
    var suggestsBranchNamesUnasked: Bool { settings.suggestionsProvider == .appleIntelligence }

    /// A branch name for the work in a worktree, from what its agents were asked, the files and
    /// diff it has changed and, for work already committed, the commits made on the branch. The
    /// name has no prefix: `newBranchName(fromTyped:)` adds the setting's. Nil without anything to
    /// go on, and when the feature is off.
    func suggestBranchName(for id: Worktree.ID) async -> String? {
        guard let suggester = suggester(for: .branchNames), isGitAvailable,
              let worktree = workspace.worktree(id: id)
        else { return nil }
        let root = worktree.path
        let titles = worktree.sessions.compactMap { session in
            session.agentTitle?.isEmpty == false ? session.agentTitle : session.suggestedTitle
        }.filter { !$0.isEmpty }
        let files = gitState(for: id)?.status.map { ($0.staged + $0.unstaged).map(\.path) } ?? []
        var base: String?
        if let project = project(ofWorktree: id) { base = await worktreeBase(for: project) }
        let git = git

        // A clean tree is what an agent that committed its work leaves behind: then the commits
        // are the best description of the branch. Read errors only take that signal away.
        let diff = (try? await git.diffText(staged: false, maxBytes: Self.suggestionDiffBytes, in: root)) ?? ""
        var subjects: [String] = []
        if let base {
            subjects = (try? await git.subjectsAhead(of: base, count: 8, in: root)) ?? []
        }
        guard !Task.isCancelled else { return nil }
        return await suggester.branchName(BranchNameContext(
            sessionTitles: titles, commitSubjects: subjects, changedFiles: Array(Set(files)).sorted(), diff: diff
        ))
    }
}
