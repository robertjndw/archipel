import AppKit
import ArchipelCore
import GitKit
import InspectorUI
import RemoteFolderKit

/// Bookkeeping for the status poll and the background fetches. Not observed.
struct GitRefreshState {
    /// Keyed by project: worktrees share one repository, so one fetch serves them all.
    var fetches: [Project.ID: FetchAttempt] = [:]
    var fetchesInFlight: Set<Project.ID> = []
    var timer: Task<Void, Never>?
}

extension AppModel {
    static let gitStatusInterval = Duration.seconds(10)
    /// `gh` is a network call per worktree, so the timer's ticks are capped at one lookup per
    /// interval. "No PR yet" and failures are asked again sooner; see `PullRequestFreshness`.
    static let pullRequestInterval = PullRequestFreshness.foundLifetime
    /// How many background fetches run at once. As many as `GitProcess.Lane.background` has room for, so
    /// none is stuck waiting there while the user starts something in its repository.
    private static let maxFetches = 2

    func makeGitStates() -> GitStateStore<Worktree.ID> {
        let environment = GitStateEnvironment(
            git: git,
            countsLines: { [weak self] in self?.settings.showsGitStatusInSidebar ?? false },
            looksUpPullRequests: { [weak self] in self?.settings.showsPullRequests ?? false },
            searchPATH: { [weak self] in await self?.toolSearchPATH() ?? "" },
            codeHost: { [weak self] root in
                guard let self else { return nil }
                let path = await toolSearchPATH()
                return root.isRemote ? gitRelay.codeHost(searchPATH: path) : GitHubClient(searchPATH: path)
            }
        )
        let store = GitStateStore<Worktree.ID>(environment: environment)
        store.onStatusRead = { [weak self] id, status in self?.followBranch(of: id, to: status.branch) }
        return store
    }

    /// The git state of a worktree, made on first use. For a worktree that is gone, only what the
    /// store still holds until the next prune.
    func gitState(for id: Worktree.ID) -> GitWorktreeState? {
        guard let worktree = workspace.worktree(id: id) else { return gitStates.existingState(for: id) }
        return gitStates.state(for: id, root: worktree.path)
    }

    /// Git keeps the branch, the workspace only remembers it. A read the store kept is never older
    /// than a switch made in the app, see `switchBranch(of:to:releasingLeftover:)`.
    private func followBranch(of id: Worktree.ID, to branch: String?) {
        guard let current = workspace.worktree(id: id), current.branch != branch else { return }
        mutate { $0.updateWorktree(id: id) { $0.branch = branch } }
    }

    /// The worktrees the status poll and the repository watchers keep current: every row a window's
    /// sidebar lists, which in "Needs Me" includes rows from other islands and collapsed projects,
    /// and each window's selected worktree, which the inspector and the tab bar draw from even when
    /// its project is collapsed. Rows that are not listed cost no git call.
    var gitStatusTargets: [Worktree.ID] {
        var ids: [Worktree.ID] = []
        var listed = Set<Worktree.ID>()
        for window in windowModels {
            for id in window.sidebarRows.map(\.id) + [window.place?.selectedWorktreeID].compactMap(\.self) where listed.insert(id).inserted {
                ids.append(id)
            }
        }
        return ids
    }

    /// Refreshes `gitStatusTargets`. Pull requests are only looked up when asked for, and then only
    /// when the last answer for that branch is older than `minimumPullRequestAge`.
    func refreshGitStatus(lookingUpPullRequests: Bool, minimumPullRequestAge: Duration = pullRequestInterval) {
        forgetRemovedWorktrees()
        refreshGitStatus(of: gitStatusTargets, lookingUpPullRequests: lookingUpPullRequests, minimumPullRequestAge: minimumPullRequestAge)
    }

    /// After a window went to another worktree or island. Reads only the worktree it opened and the rows
    /// that are not in `listed`, the ones shown before. Otherwise going through a long sidebar with the
    /// arrow keys would read all of it at every step.
    func refreshGitStatus(ofWindows moved: Set<WindowPlace.ID>, listedBefore listed: Set<Worktree.ID>) {
        forgetRemovedWorktrees()
        let opened = Set(windowModels.filter { moved.contains($0.id) }.compactMap { $0.place?.selectedWorktreeID })
        refreshGitStatus(of: gitStatusTargets.filter { opened.contains($0) || !listed.contains($0) }, lookingUpPullRequests: true)
    }

    private func forgetRemovedWorktrees() {
        pruneRemovedState(keeping: Set(workspace.allWorktrees.map(\.id)))
        InspectorView.forgetWorktrees(except: workspace.allWorktrees.lazy.map(\.path))
    }

    func refreshGitStatus(of ids: [Worktree.ID], lookingUpPullRequests: Bool, minimumPullRequestAge: Duration = pullRequestInterval) {
        guard isGitAvailable else { return }
        let request = GitRefreshRequest(pullRequestAge: lookingUpPullRequests ? minimumPullRequestAge : nil)
        for id in ids { gitState(for: id)?.requestRefresh(request) }
    }

    func startGitStatusTimer() {
        guard gitRefresh.timer == nil else { return }
        gitRefresh.timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.gitStatusInterval)
                guard !Task.isCancelled, let self else { return }
                if NSApp.isActive || self.isMainWindowVisible {
                    self.refreshGitStatus(lookingUpPullRequests: true)
                    self.refreshMissingWorktrees()
                    self.fetchRemotesIfDue()
                    // An agent installed from one of the app's own terminals should not stay
                    // greyed out until the user happens to switch apps and back. On a machine, closing
                    // the shell it was installed in is what looks again.
                    self.refreshAgentAvailability()
                    self.refreshLoginEnvironmentIfProfilesChanged()
                }
            }
        }
    }

    func stopGitStatusTimer() {
        gitRefresh.timer?.cancel()
        gitRefresh.timer = nil
    }

    /// Fetches the projects that are due (see `FetchAttempt`) on the islands the windows show, then
    /// refreshes their worktrees so the behind counts move. A few at a time, those with an open worktree
    /// first. Failures are silent: without a network, a password or a remote the counts stay as they were.
    func fetchRemotesIfDue() {
        guard settings.fetchesAutomatically, isGitAvailable else { return }
        let places = windowModels.compactMap(\.place)
        let islands = Set(places.compactMap(\.selectedIslandID))
        let open = Set(places.compactMap(\.selectedWorktreeID))
        let projects = workspace.islands.filter { islands.contains($0.id) }.flatMap(\.projects)
        let opened = projects.filter { $0.worktrees.contains { open.contains($0.id) } }
        let others = projects.filter { !$0.worktrees.contains { open.contains($0.id) } }
        for project in opened + others {
            guard gitRefresh.fetchesInFlight.count < Self.maxFetches else { return }
            guard gitRefresh.fetches[project.id]?.isDue() ?? true, !gitRefresh.fetchesInFlight.contains(project.id) else { continue }
            let states = project.worktrees.compactMap { gitStates.existingState(for: $0.id) }
            // Two git operations at once in one repository get in each other's way. The fetch is still
            // due afterwards.
            guard states.allSatisfy({ $0.operation == nil }) else { continue }
            // Without an upstream anywhere there is nothing a fetch could make "behind". One that is
            // gone or not there yet counts: the fetch is what notices the branch being pushed.
            guard states.contains(where: { state in
                guard let status = state.status else { return false }
                return status.upstream != nil || status.goneUpstream != nil || status.pendingUpstream != nil
            }) else { continue }
            fetchRemote(of: project)
        }
    }

    private func fetchRemote(of project: Project) {
        gitRefresh.fetchesInFlight.insert(project.id)
        let git = git
        let folder = project.folderURL
        Task { [weak self] in
            let fetched = (try? await git.fetch(in: folder)) != nil
            guard let self else { return }
            self.gitRefresh.fetchesInFlight.remove(project.id)
            guard let project = self.workspace.project(id: project.id) else { return self.fetchRemotesIfDue() }
            self.gitRefresh.fetches[project.id, default: FetchAttempt()].ended(successfully: fetched)
            if fetched { self.refreshGitStatus(of: project.worktrees.map(\.id), lookingUpPullRequests: false) }
            // There is room for the next one.
            self.fetchRemotesIfDue()
        }
    }

    func rowContent(for worktree: Worktree) -> WorktreeRowContent {
        // Not `gitState(for:)`, which looks the worktree up: every row would then be redrawn for any
        // change to the workspace.
        let state = gitStates.state(for: worktree.id, root: worktree.path)
        let git = state.summary.map {
            WorktreeGitState(
                changedFiles: $0.changedFiles,
                ahead: $0.ahead,
                behind: $0.behind,
                insertions: $0.diffStat?.insertions ?? 0,
                deletions: $0.diffStat?.deletions ?? 0,
                pullRequest: state.pullRequest.map(Self.badge(for:))
            )
        }
        let options = WorktreeRowContent.Options(
            showsGitStatus: settings.showsGitStatusInSidebar,
            showsPullRequests: settings.showsPullRequests && settings.showsPullRequestsInSidebar,
            showsMessages: settings.showsAgentMessagesInSidebar
        )
        let subject = rowSubject(of: worktree.attentionIDs, activities: activities)
        let activity = subject.flatMap { activities[$0] }
        var line = AttentionLines.Display.raw
        if let subject, let activity { line = attentionLineDisplay(for: subject, activity: activity) }
        return WorktreeRowContent(
            worktree: worktree,
            activity: activity,
            of: subject,
            git: git,
            options: options,
            agentOverrides: agentOverrides(in: worktree),
            attentionLine: line
        )
    }

    /// The pull request of the branch the worktree has checked out, while pull requests are shown
    /// at all. A lookup made for a branch it has since switched away from does not count.
    func pullRequestBadge(for id: Worktree.ID) -> PullRequestBadge? {
        gitState(for: id)?.pullRequest.map(Self.badge(for:))
    }

    private static func badge(for pullRequest: GitPullRequest) -> PullRequestBadge {
        let state: PullRequestBadge.State = switch pullRequest.state {
        case .open: pullRequest.isDraft ? .draft : .open
        case .merged: .merged
        case .closed: .closed
        }
        // A merged or closed pull request keeps its last checks, which say nothing useful anymore.
        let checks: PullRequestBadge.Checks? = if pullRequest.state == .open {
            switch pullRequest.checkSummary {
            case .failing(let failed, let total): .failing(failed: failed, total: total)
            case .running: .running
            case .passing: .passing
            case nil: nil
            }
        } else {
            nil
        }
        return PullRequestBadge(number: pullRequest.number, state: state, checks: checks, hasConflicts: pullRequest.hasConflicts)
    }
}

#if DEBUG
extension AppModel {
    /// Shows `summary` and `pullRequest` for the worktree as if git had reported them. A summary has
    /// only a count of files, so the status is made up of as many placeholders.
    func showGitForPreview(_ id: Worktree.ID, root: URL, summary: GitSummary, pullRequest: PullRequestLookup? = nil) {
        let status = GitStatus(
            branch: summary.branch,
            staged: [],
            unstaged: (0..<summary.changedFiles).map { GitFileChange(path: "File\($0).swift", kind: .modified) },
            upstream: summary.upstream,
            ahead: summary.ahead,
            behind: summary.behind,
            goneUpstream: summary.goneUpstream,
            pendingUpstream: summary.pendingUpstream
        )
        gitStates.show(.preview(root: root, status: status, diffStat: summary.diffStat, pullRequest: pullRequest), for: id)
    }

    func showGitForPreview(_ summaries: [Worktree.ID: GitSummary], pullRequests: [Worktree.ID: PullRequestLookup] = [:]) {
        for (id, summary) in summaries {
            guard let worktree = workspace.worktree(id: id) else { continue }
            showGitForPreview(id, root: worktree.path, summary: summary, pullRequest: pullRequests[id])
        }
    }
}
#endif
