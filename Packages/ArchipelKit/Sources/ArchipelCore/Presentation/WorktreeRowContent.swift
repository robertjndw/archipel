import Foundation

/// Repository state of a worktree as the sidebar shows it. ArchipelCore does not know git, so the app
/// fills this in from its own git summary.
public struct WorktreeGitState: Equatable, Sendable {
    public var changedFiles: Int
    public var ahead: Int
    public var behind: Int
    public var insertions: Int
    public var deletions: Int
    public var pullRequest: PullRequestBadge?

    public init(
        changedFiles: Int = 0,
        ahead: Int = 0,
        behind: Int = 0,
        insertions: Int = 0,
        deletions: Int = 0,
        pullRequest: PullRequestBadge? = nil
    ) {
        self.changedFiles = changedFiles
        self.ahead = ahead
        self.behind = behind
        self.insertions = insertions
        self.deletions = deletions
        self.pullRequest = pullRequest
    }
}

public struct PullRequestBadge: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case open, draft, merged, closed
    }

    /// Mirrors the host's check summary without ArchipelCore knowing about GitKit.
    public enum Checks: Equatable, Sendable {
        case passing, running
        case failing(failed: Int, total: Int)
    }

    public var number: Int
    public var state: State
    public var checks: Checks?
    /// The host reports that the pull request can't be merged into its base branch as it is.
    public var hasConflicts: Bool

    public init(number: Int, state: State, checks: Checks? = nil, hasConflicts: Bool = false) {
        self.number = number
        self.state = state
        self.checks = checks
        self.hasConflicts = hasConflicts
    }

    public var title: String { "#\(number)" }

    public var accessibilityLabel: String {
        let state = switch state {
        case .open: String(localized: "open", comment: "State of a pull request")
        case .draft: String(localized: "draft", comment: "State of a pull request")
        case .merged: String(localized: "merged", comment: "State of a pull request")
        case .closed: String(localized: "closed", comment: "State of a pull request")
        }
        var label = String(localized: "Pull request \(number), \(state)")
        if hasConflicts {
            // Its own string rather than the help text's: this one continues a sentence.
            label = String(localized: "\(label), conflicts with the base branch", comment: "Pull request label followed by its conflicts")
        }
        guard let checksLabel else { return label }
        return String(localized: "\(label), \(checksLabel)", comment: "Pull request label followed by the state of its checks")
    }

    private var conflictsHelp: String { String(localized: "Conflicts with the base branch") }

    /// Everything the badge's glyph and color say, for hover text. Nil for a badge with nothing to add
    /// to its number. Conflicts come first, as they do in the Pull Request tab.
    public var statusHelp: String? {
        let parts = [hasConflicts ? conflictsHelp : nil, checksHelp].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// What the checks glyph means, for hover text. Nil without checks.
    public var checksHelp: String? {
        switch checks {
        case nil: nil
        case .passing: String(localized: "All checks passed")
        case .running: String(localized: "Checks running")
        case .failing(let failed, let total): failingText(failed: failed, total: total)
        }
    }

    private var checksLabel: String? {
        switch checks {
        case .passing: String(localized: "checks passing")
        case .running: String(localized: "checks running")
        default: checksHelp
        }
    }

    private func failingText(failed: Int, total: Int) -> String {
        failed == 1
            ? String(localized: "1 of \(total) checks failing")
            : String(localized: "\(failed) of \(total) checks failing")
    }
}

/// What one worktree row in the sidebar shows, decided in one place so the view only lays it out.
///
/// The row has two lines. The first is the branch with the state of its most pressing session at the
/// trailing edge. The second is either what the agent said, while that matters, or a line of metadata.
public struct WorktreeRowContent: Equatable, Sendable {
    /// Which optional parts the user wants in the sidebar.
    public struct Options: Equatable, Sendable {
        public var showsGitStatus: Bool
        public var showsPullRequests: Bool
        public var showsMessages: Bool

        public init(showsGitStatus: Bool = true, showsPullRequests: Bool = true, showsMessages: Bool = true) {
            self.showsGitStatus = showsGitStatus
            self.showsPullRequests = showsPullRequests
            self.showsMessages = showsMessages
        }

        public static let all = Options()
    }

    public enum Trailing: Equatable, Sendable {
        case status(SessionActivity)
        case none
    }

    public enum Detail: Equatable, Sendable {
        /// Something the agent said. `needsUser` is set while it is waiting on an answer.
        case message(String, needsUser: Bool)
        /// Metadata in display order, as several variants from fullest to sparsest: the view shows the
        /// first that fits the sidebar's width.
        case metadata([[MetadataItem]])
    }

    public enum MetadataItem: Equatable, Sendable, Identifiable {
        case pullRequest(PullRequestBadge)
        case diff(insertions: Int, deletions: Int)
        case changedFiles(Int)
        /// At least one of them is non-zero.
        case aheadBehind(ahead: Int, behind: Int)
        /// The folder, when it says something the branch name does not.
        case folder(String)

        public var id: String {
            switch self {
            case .pullRequest: "pullRequest"
            case .diff: "diff"
            case .changedFiles: "changedFiles"
            case .aheadBehind: "aheadBehind"
            case .folder: "folder"
            }
        }

        public var accessibilityLabel: String {
            switch self {
            case .pullRequest(let badge):
                return badge.accessibilityLabel
            case .diff(let insertions, let deletions):
                return [
                    insertions == 1 ? String(localized: "1 line added") : String(localized: "\(insertions) lines added"),
                    deletions == 1 ? String(localized: "1 line removed") : String(localized: "\(deletions) lines removed"),
                ].joined(separator: ", ")
            case .changedFiles(let count):
                return count == 1 ? String(localized: "1 changed file") : String(localized: "\(count) changed files")
            case .aheadBehind(let ahead, let behind):
                var parts: [String] = []
                if ahead > 0 { parts.append(ahead == 1 ? String(localized: "1 commit ahead") : String(localized: "\(ahead) commits ahead")) }
                if behind > 0 { parts.append(behind == 1 ? String(localized: "1 commit behind") : String(localized: "\(behind) commits behind")) }
                return parts.joined(separator: ", ")
            case .folder(let name):
                return String(localized: "Folder \(name)")
            }
        }

        /// Lower survives longer when the row is narrow. The pull request is what the user acts on
        /// next and the line counts say how big the change is; the file count mostly restates the line
        /// counts.
        var keepPriority: Int {
            switch self {
            case .pullRequest: 0
            case .diff: 1
            case .aheadBehind: 2
            case .changedFiles: 3
            case .folder: 4
            }
        }
    }

    public var title: String
    /// The agent of the worktree's only session. The row draws it as its icon, the way a favicon
    /// stands for a tab, so the second line doesn't spend itself on naming the agent.
    public var agent: AgentKind?
    public var detail: Detail?
    public var isUnread: Bool
    public var trailing: Trailing
    /// The session or run `trailing` is about.
    public var subject: UUID?
    private var metadataBehindMessage: [[MetadataItem]] = []

    /// `agentOverrides` names the agent a session acts as right now where that differs from the one
    /// it was created with, such as Claude started by hand in a shell tab. `attentionLine` says how to
    /// show the last message of `activity`, which is that of `subject`.
    public init(
        worktree: Worktree,
        activity: SessionActivity?,
        of subject: UUID? = nil,
        git: WorktreeGitState?,
        options: Options = .all,
        agentOverrides: [Session.ID: AgentKind] = [:],
        attentionLine: AttentionLines.Display = .raw
    ) {
        title = worktree.displayName
        agent = worktree.sessions.count == 1 && worktree.orchestratorRunIDs.isEmpty
            ? agentOverrides[worktree.sessions[0].id] ?? worktree.sessions[0].agent
            : nil
        isUnread = activity.map { $0.unread && !$0.isLastKnown } ?? false
        trailing = activity.map(Trailing.status) ?? .none
        self.subject = subject

        let items = Self.metadataItems(worktree: worktree, git: git, options: options)
        if options.showsMessages, let activity, let message = Self.messageWorthShowing(activity, line: attentionLine) {
            detail = .message(message, needsUser: activity.needsUser)
            metadataBehindMessage = items.isEmpty ? [] : Self.variants(of: items)
            return
        }
        detail = items.isEmpty ? nil : .metadata(Self.variants(of: items))
    }

    /// The fullest variant, or nothing when the second line is a message.
    public var metadata: [MetadataItem] {
        if case .metadata(let variants) = detail { return variants.first ?? [] }
        return []
    }

    /// Every metadata variant from fullest to sparsest, also when the second line is a message:
    /// compact rows show the message only on hover and keep the metadata in view.
    public var metadataVariants: [[MetadataItem]] {
        switch detail {
        case .metadata(let variants): variants
        case .message, nil: metadataBehindMessage
        }
    }

    /// One sentence for VoiceOver covering the compact symbols and numbers.
    public var metadataAccessibilityLabel: String {
        (metadataVariants.first ?? []).map(\.accessibilityLabel).joined(separator: ", ")
    }

    /// A message is shown while the agent waits for the user, and after a finished turn until the user
    /// has looked at it. Once read, the row falls back to the quieter metadata line. An unread exit
    /// needs the user too, but what the agent last said is not what there is to see.
    ///
    /// While a condensed line is being written the row keeps its metadata a moment longer: showing
    /// the raw message first would make the line change twice, and possibly its height with it.
    static func messageWorthShowing(_ activity: SessionActivity, line: AttentionLines.Display = .raw) -> String? {
        if case .exited = activity.status { return nil }
        guard activity.needsMe,
              let message = activity.lastMessage
        else { return nil }
        switch line {
        case .raw: break
        case .line(let line): return line
        case .pending: return nil
        }
        // Agents send multi-line messages; the row has one line, and a leading blank line would show nothing.
        let flattened = message.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !flattened.isEmpty else { return nil }
        // A request can quote a command, where a backtick may be the shell's.
        return message == activity.pendingRequest?.summary ? flattened : withoutCodeMarks(flattened)
    }

    /// Agents write Markdown, and the row has no inline code to show for the backticks around one.
    private static func withoutCodeMarks(_ text: String) -> String {
        text.replacing(/`([^`]+)`/) { $0.1 }
    }

    static func metadataItems(worktree: Worktree, git: WorktreeGitState?, options: Options) -> [MetadataItem] {
        var items: [MetadataItem] = []
        if options.showsPullRequests, let pullRequest = git?.pullRequest {
            items.append(.pullRequest(pullRequest))
        }
        if options.showsGitStatus, let git {
            if git.insertions > 0 || git.deletions > 0 {
                items.append(.diff(insertions: git.insertions, deletions: git.deletions))
            }
            if git.changedFiles > 0 { items.append(.changedFiles(git.changedFiles)) }
            if git.ahead > 0 || git.behind > 0 { items.append(.aheadBehind(ahead: git.ahead, behind: git.behind)) }
        }
        // The folder only adds something when the first line shows the branch instead of it, and the
        // main checkout's folder is the project, which the section header already names.
        // Worktrees made here have their folder named after the branch, which says nothing new either.
        let folder = worktree.path.lastPathComponent
        if items.isEmpty, !worktree.isMain, let branch = worktree.branch,
           folder != branch, folder != WorktreeLocation.folderName(forBranch: branch) {
            items.append(.folder(folder))
        }
        return items
    }

    /// Drops the least important item one at a time, keeping display order, down to a single item.
    static func variants(of items: [MetadataItem]) -> [[MetadataItem]] {
        var current = items
        var result = [current]
        while current.count > 1, let weakest = current.max(by: { $0.keepPriority < $1.keepPriority }) {
            current.removeAll { $0 == weakest }
            result.append(current)
        }
        return result
    }
}

/// A session or an orchestrator run listed under its worktree row.
public struct SessionRowContent: Equatable, Sendable, Identifiable {
    /// The session's id, or the run's.
    public var id: UUID
    public var title: String
    /// Nil for a run, which has several.
    public var agent: AgentKind?
    public var activity: SessionActivity
    /// The one in the worktree's focused pane, which is what the content area shows.
    public var isFocused: Bool

    /// Only worktrees with several sessions or runs get these rows: with one, the worktree row already is
    /// the session, and an extra row would just repeat it. Rows use tab bar order. `focusedID` can be
    /// either's.
    public static func rows(
        for worktree: Worktree,
        activities: [Session.ID: SessionActivity],
        focusedID: UUID?,
        agentOverrides: [Session.ID: AgentKind] = [:],
        runTitle: (UUID) -> String
    ) -> [SessionRowContent] {
        guard worktree.attentionIDs.count > 1 else { return [] }
        let sessions = Dictionary(worktree.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return worktree.attentionIDsInTabOrder.map { id in
            let session = sessions[id]
            return SessionRowContent(
                id: id,
                title: session?.displayTitle ?? runTitle(id),
                agent: session.map { agentOverrides[id] ?? $0.agent },
                activity: activities[id] ?? SessionActivity(),
                isFocused: id == focusedID
            )
        }
    }
}
