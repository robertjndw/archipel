import AgentKit
import ArchipelCore
import Foundation
import GitKit

/// Where a project's issues come from, resolved once per sheet. Reading `origin` and picking the
/// source runs no tracker tool, so a typed `#42` can be recognised even with lookups turned off.
struct IssueTracker: Sendable {
    let source: any IssueSource
    /// The project's origin URL, which links to its issues must belong to.
    let origin: String?

    /// The issue a search field's text names, if any. A pasted link is also matched against
    /// `loaded`: in a fork the tracker can list the upstream repository, whose links are not the
    /// origin's and which `issueID(fromTyped:origin:)` therefore turns down.
    func issueID(fromTyped text: String, among loaded: [Issue]) -> Issue.ID? {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = source.issueID(fromTyped: typed, origin: origin) { return id }
        guard let link = Self.comparableLink(typed) else { return nil }
        return loaded.first { Self.comparableLink($0.url.absoluteString) == link }?.id
    }

    /// A link without scheme, query, fragment or trailing slash, ignoring case, so a link copied
    /// from the address bar matches the one the tracker reported.
    private static func comparableLink(_ text: String) -> String? {
        guard let components = URLComponents(string: text), let host = components.host, !host.isEmpty else { return nil }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        guard !path.isEmpty else { return nil }
        return (host + path).lowercased()
    }
}

extension AppModel {
    /// What an issue row starts. Every agent that accepts prompts takes one on its command line or
    /// in its chat. The default agent comes first even when it is not installed, as with ⌘T: its
    /// session then says what is missing. A shell cannot take the issue, so the next agent in the
    /// menu that can and is installed stands in.
    var issueAgent: (any AgentAdapter)? {
        let preferred = defaultAgent
        if preferred.capabilities.acceptsPrompts { return preferred }
        return agentsInMenuOrder.first { $0.capabilities.acceptsPrompts && canStartSession(with: $0) }
    }

    /// The same switch that keeps the sidebar and the clone sheet from asking about pull requests:
    /// someone who turned it off does not want the app talking to the tracker at all.
    var readsIssues: Bool { settings.showsPullRequests }

    static var issuesTurnedOffMessage: String {
        String(localized: "Issues follow the Pull Requests setting, which is turned off.")
    }

    func issueTracker(for project: Project) async -> IssueTracker {
        let origin = isGitAvailable ? await git.originURL(in: project.folderURL) : nil
        let source = IssueSources.source(forOrigin: origin) { [weak self] in await self?.toolSearchPATH() ?? "" }
        return IssueTracker(source: source, origin: origin)
    }

    /// Open issues, most recently updated first. Throws `IssueSourceError` or `CancellationError`.
    func issues(for project: Project, from tracker: IssueTracker) async throws -> [Issue] {
        guard readsIssues else { throw IssueSourceError.failed(Self.issuesTurnedOffMessage) }
        let issues = try await tracker.source.issues(in: project.folderURL)
        lastIssues[project.id] = issues
        return issues
    }

    /// One issue with its current text, for a `#42` that is not among the open ones listed.
    func issue(_ id: Issue.ID, for project: Project, from tracker: IssueTracker) async throws -> Issue {
        guard readsIssues else { throw IssueSourceError.failed(Self.issuesTurnedOffMessage) }
        return try await tracker.source.issue(id, in: project.folderURL)
    }

    struct IssueWorktreeCreation {
        var creation: WorktreeCreation
        /// Nil when no agent could take the issue; the worktree was created all the same.
        var agent: (any AgentAdapter)?
    }

    /// A worktree on a new branch named after the issue, with an agent started on it. The issue is
    /// read again first, since the list leaves bodies out and the text may have changed since; if
    /// that fails nothing has been created. `creating` is called once the text is in, for the
    /// sheet's working label.
    ///
    /// Cancellable until git starts adding the worktree. After that the worktree exists and the
    /// agent starts with it, so a late Cancel never leaves a worktree without the issue's session.
    func createWorktree(in project: Project, issue: Issue, from tracker: IssueTracker, creating: () -> Void = {}) async throws -> IssueWorktreeCreation {
        try requireGit()
        let current = try await self.issue(issue.id, for: project, from: tracker)
        try Task.checkCancellation()
        let prompt = current.prompt(readMoreCommand: tracker.source.readMoreCommand(for: current.id))
        creating()

        let project = workspace.project(id: project.id) ?? project
        guard let base = newBranchName(fromTyped: current.branchName) else {
            throw GitError(message: String(localized: "No branch name could be made from the issue."))
        }
        let isTaken = try await newWorktreeNameCheck(in: project)
        // Picking the same issue again is how to get a second worktree for it, so a taken name gets
        // a number instead of failing.
        guard let branch = ([base] + (2...100).map { "\(base)-\($0)" }).first(where: { !isTaken($0, worktreePath(for: project, branch: $0)) }) else {
            throw GitError(message: String(localized: "Every branch name for this issue up to \(base)-100 is taken."))
        }
        let creation = try await createWorktree(in: project, branch: branch, createBranch: true)
        // No await between the worktree appearing and this, so the setup script's tab, started
        // with the worktree, is never left selected over the agent.
        let agent = issueAgent
        if let agent { newSession(in: creation.worktreeID, agent: agent, initialPrompt: prompt) }
        return IssueWorktreeCreation(creation: creation, agent: agent)
    }

    /// Whether a new worktree's branch or folder would collide with something: a branch of the
    /// same name, local or pushed, or a folder that is registered or on disk. Read once, then asked
    /// for as many candidates as needed.
    func newWorktreeNameCheck(in project: Project) async throws -> (_ branch: String, _ folder: URL) -> Bool {
        // An archived worktree's branch may have been deleted since; restoring recreates it.
        let taken = try await takenBranchNames(in: project).union(project.archivedWorktrees.compactMap(\.worktree.branch))
        // git keeps a worktree registered after its folder is deleted by hand, and adding another
        // one at that path fails, so registered paths count as taken alongside folders on disk.
        var registered = Set(try await git.worktrees(of: project.folderURL).map { Project.worktreeKey($0.path) })
        registered.formUnion(project.worktrees.map { Project.worktreeKey($0.path) })
        // Restoring brings an archived worktree back at its old path, which must still be free then.
        registered.formUnion(workspace.allArchivedWorktrees.map { Project.worktreeKey($0.path) })
        return { branch, folder in
            GitClient.branchNameConflicts(branch, with: taken)
                || registered.contains(Project.worktreeKey(folder))
                || FileManager.default.fileExists(atPath: folder.path(percentEncoded: false))
        }
    }
}
