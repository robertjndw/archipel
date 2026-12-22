import ArchipelCore
import Foundation
import GitKit

/// One row of the palette's branch list.
struct BranchSuggestion: Identifiable, Equatable {
    enum Kind: Equatable {
        case current
        case local
        /// Checked out in another worktree; the ID is that worktree's when it is in the sidebar.
        case elsewhere(Worktree.ID?)
        case remote
        case create
    }

    var kind: Kind
    var title: String
    var detail: String
    var help: String? = nil
    var matches: [Int] = []

    var id: String {
        switch kind {
        case .current: "current"
        case .local: "local:\(title)"
        case .elsewhere: "elsewhere:\(title)"
        case .remote: "remote:\(title)"
        case .create: "create"
        }
    }

    var symbol: String {
        switch kind {
        case .current: "checkmark"
        case .local: "arrow.triangle.branch"
        case .elsewhere: "arrow.forward.circle"
        case .remote: "cloud"
        case .create: "plus.circle"
        }
    }

    var isActionable: Bool {
        switch kind {
        case .current, .elsewhere(nil): false
        default: true
        }
    }

    /// Sort order of the groups before ranking. Ranking is stable, so ties keep this order.
    var order: Int {
        switch kind {
        case .current: 0
        case .local: 1
        case .elsewhere: 2
        case .remote: 3
        case .create: 4
        }
    }
}

/// The branches of a repository as seen from one of its worktrees, and what typing into a branch
/// search offers out of them.
struct BranchList: Equatable {
    var current: String?
    var local: [String] = [] {
        didSet { localNames = Set(local) }
    }
    var remote: [String] = []
    /// Branches checked out in other worktrees of the repository, with that worktree's folder. git
    /// refuses to check a branch out twice, so these are offered as a jump to that worktree instead.
    var elsewhere: [String: URL] = [:]
    /// `local` as a set, for the name checks that run on every keystroke.
    private(set) var localNames: Set<String> = []

    init(current: String? = nil, local: [String] = [], remote: [String] = [], elsewhere: [String: URL] = [:]) {
        self.current = current
        self.local = local
        self.remote = remote
        self.elsewhere = elsewhere
        localNames = Set(local)
    }

    static func load(for worktree: Worktree, in project: Project, git: GitClient) async throws -> BranchList {
        // In parallel, because one after the other is slow enough to watch the list fill up.
        async let current = git.currentBranch(in: worktree.path)
        async let worktrees = git.worktrees(of: project.folderURL)
        async let local = git.localBranches(in: project.folderURL)
        async let remote = git.remoteBranches(in: project.folderURL)

        var list = BranchList(current: await current)
        let own = worktree.path.standardizedFileURL.path
        for entry in try await worktrees {
            // The rule of `AppModel.checkedOutBranches(of:)`, applied here because the folders are
            // needed too: switching to the branch of a worktree whose folder was deleted drops what
            // is left of it, while one that is only out of reach still holds its branch.
            guard let branch = entry.branch, !AppModel.isLeftover(entry), entry.path.standardizedFileURL.path != own else { continue }
            list.elsewhere[branch] = entry.path
        }
        list.local = try await local
        list.remote = try await remote
        return list
    }

    /// What typing would create, or nil when that branch already exists. A remote-only branch counts
    /// as existing, with or without the configured prefix: someone who types its name means that
    /// branch, not a new and unrelated one off the base. `name` is the typed text as a branch name,
    /// see `AppModel.newBranchName(fromTyped:)`.
    func createName(_ name: String?, typed query: String) -> String? {
        guard let name, !localNames.contains(name) else { return nil }
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteOnly = Set(remote.compactMap { branch in
            branch.firstIndex(of: "/").map { String(branch[branch.index(after: $0)...]) }
        }).subtracting(localNames)
        return remoteOnly.contains(name) || remoteOnly.contains(typed) ? nil : name
    }

    /// The rows for `query`, best match first. `createName` adds the offer to create that branch
    /// from `baseBranch` at the end. `sidebarWorktree` finds the worktree in the sidebar that has a folder.
    func suggestions(
        matching query: String, createName: String?, baseBranch: String, sidebarWorktree: (URL) -> Worktree?
    ) -> [BranchSuggestion] {
        // Local branches first, then ones checked out in another worktree, then remote-only ones.
        var candidates: [BranchSuggestion] = []
        for branch in local where branch != current {
            if let path = elsewhere[branch] {
                let target = sidebarWorktree(path)
                candidates.append(BranchSuggestion(
                    kind: .elsewhere(target?.id),
                    title: branch,
                    detail: String(localized: "In \(path.lastPathComponent)"),
                    help: target == nil
                        ? String(localized: "Checked out in \(path.abbreviatedPath), which isn't in the sidebar. A branch can only be checked out in one worktree.")
                        : String(localized: "Checked out in \(path.abbreviatedPath). A branch can only be checked out in one worktree, so this goes there instead.")
                ))
            } else {
                candidates.append(BranchSuggestion(kind: .local, title: branch, detail: String(localized: "Branch")))
            }
        }
        for branch in remote {
            // origin/feature is offered as feature, unless a local feature already exists.
            guard let slash = branch.firstIndex(of: "/") else { continue }
            let name = String(branch[branch.index(after: slash)...])
            guard !localNames.contains(name) else { continue }
            candidates.append(BranchSuggestion(kind: .remote, title: branch, detail: String(localized: "Remote"), help: String(localized: "Creates \(name) tracking \(branch)")))
        }
        candidates.sort { $0.order < $1.order }
        if let current {
            candidates.insert(BranchSuggestion(kind: .current, title: current, detail: String(localized: "Current")), at: 0)
        }

        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows = FuzzyMatcher.rank(candidates, query: typed, limit: 50) { $0.title }.map { ranked in
            var row = ranked.item
            row.matches = ranked.match.positions
            return row
        }
        guard let name = createName else { return rows }

        let create = BranchSuggestion(
            kind: .create,
            title: name,
            detail: String(localized: "from \(baseBranch)"),
            help: String(localized: "Creates \(name) from \(baseBranch) and switches to it")
        )
        // Below the branches that match: a few typed letters mostly mean one of those, and Return
        // must not make a branch out of half a name.
        rows.append(create)
        return rows
    }
}
