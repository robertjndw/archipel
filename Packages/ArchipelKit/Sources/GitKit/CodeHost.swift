import Foundation

/// Which kind of service hosts a repository's change requests. Only GitHub for now; GitLab is meant
/// to slot in as another case with its own `CodeHost`, without the callers learning its vocabulary.
public enum CodeHostKind: Sendable, Equatable {
    case gitHub

    /// What the host calls a change request, for text sent to agents. Not localized: agents read it.
    public var changeRequestNoun: String {
        switch self {
        case .gitHub: "pull request"
        }
    }

    /// The host's name as the user knows it, for "Open on GitHub".
    public var displayName: String {
        switch self {
        case .gitHub: "GitHub"
        }
    }

    /// How the host writes a change request's number. GitLab will want "!86".
    public func displayNumber(_ number: Int) -> String {
        switch self {
        case .gitHub: "#\(number)"
        }
    }
}

/// A service that hosts change requests and their CI, reached through its command line tool.
///
/// Everything it returns is in neutral types, so the sidebar, the prompt and the freshness rules never
/// ask which host they are talking to.
public protocol CodeHost: Sendable {
    var kind: CodeHostKind { get }
    /// The change request (PR/MR) whose head is the folder's current branch, with its checks; nil when none.
    /// Throws a `CodeHostProblem` for what the host's tool said.
    func changeRequest(in folder: URL) async throws -> GitPullRequest?
    /// The failing part of a check's log, already cleaned of host-specific prefixes; nil when the
    /// host has none (external CI, no `logReference`).
    func failedLog(of check: CICheck, in folder: URL) async throws -> String?
    /// Shell command an agent can run for the whole log, named in the prompt; nil when there is none.
    func fullLogCommand(for check: CICheck) -> String?
    /// Outdated ones are among them, marked as such. They are not for agents, see `ReviewThread.isOutdated`.
    func unresolvedReviewThreads(of request: GitPullRequest, in folder: URL) async throws -> [ReviewThread]
    /// Marks the thread resolved on the host. Throws when the host refused or did not confirm it, so
    /// a caller that hid the thread early can bring it back.
    func resolveReviewThread(_ thread: ReviewThread, of request: GitPullRequest, in folder: URL) async throws
}

public struct GitPullRequest: Equatable, Sendable {
    public var number: Int
    public var url: URL
    public var title: String
    public var state: State
    public var isDraft: Bool
    /// The last commit of the head branch as the host has it. For a merged pull request that is the
    /// last commit that went in, which is how a local branch is recognised as merged after a squash
    /// or a rebase, when git itself cannot tell.
    public var headCommit: String?
    /// The branch the change request comes from and the one it goes into, as the host names them.
    /// Nil when the host left them out.
    public var headBranch: String?
    public var baseBranch: String?
    public var host: CodeHostKind
    /// The checks on the head commit as the host reports them, in its order.
    public var checks: [CICheck]
    public var mergeability: Mergeability
    /// Nil when nobody has to review it, or the host did not say.
    public var reviewDecision: ReviewDecision?

    public enum ReviewDecision: Sendable, Equatable {
        case approved, changesRequested, reviewRequired
    }

    public enum State: String, Sendable {
        case open, merged, closed
    }

    /// Whether the head branch merges into the base without conflicts, as the host worked it out.
    public enum Mergeability: Sendable, Equatable {
        /// The host has not worked it out yet, which it does lazily after every push to either
        /// branch, or it did not say.
        case unknown
        case mergeable
        case conflicting
    }

    public init(
        number: Int, url: URL, title: String, state: State, isDraft: Bool, headCommit: String? = nil,
        headBranch: String? = nil, baseBranch: String? = nil, host: CodeHostKind = .gitHub, checks: [CICheck] = [],
        mergeability: Mergeability = .unknown, reviewDecision: ReviewDecision? = nil
    ) {
        self.number = number
        self.url = url
        self.title = title
        self.state = state
        self.isDraft = isDraft
        self.headCommit = headCommit
        self.headBranch = headBranch
        self.baseBranch = baseBranch
        self.host = host
        self.checks = checks
        self.mergeability = mergeability
        self.reviewDecision = reviewDecision
    }

    public var checkSummary: CheckSummary? { CheckSummary(checks) }

    /// Only an open change request: the host stops working out conflicts once it is merged or closed.
    public var hasConflicts: Bool { state == .open && mergeability == .conflicting }

    public var displayNumber: String { host.displayNumber(number) }
}

public struct CICheck: Equatable, Sendable {
    public var name: String
    /// The workflow or pipeline the check belongs to, when the host groups checks that way. Two
    /// workflows often have a job of the same name ("build"), so it is part of what tells checks apart.
    public var workflow: String?
    /// What set the workflow off, such as `push`. Only when the same check ran for more than one reason,
    /// and each of them counts by itself.
    public var event: String?
    public var status: Status
    public var detailsURL: URL?
    /// Opaque to everyone but the host that made it, which reads it back to fetch the log. Nil for
    /// checks whose log the host cannot give, such as a status posted by an outside CI service.
    public var logReference: String?
    /// Nil while the check waits for a runner, or if the host doesn't report it.
    public var startedAt: Date?
    public var completedAt: Date?

    public enum Status: Sendable, Equatable {
        case pending, passed, failed, skipped
    }

    public init(
        name: String, workflow: String? = nil, event: String? = nil, status: Status, detailsURL: URL? = nil, logReference: String? = nil,
        startedAt: Date? = nil, completedAt: Date? = nil
    ) {
        self.name = name
        self.workflow = workflow
        self.event = event
        self.status = status
        self.detailsURL = detailsURL
        self.logReference = logReference
        self.startedAt = startedAt
        self.completedAt = completedAt
    }
}

/// The one-glance state of a change request's checks.
public enum CheckSummary: Equatable, Sendable {
    case failing(failed: Int, total: Int)
    case running(pending: Int, total: Int)
    case passing(total: Int)

    /// Nil without checks. A failure wins over checks still running, since nothing that finishes
    /// later can turn the result green again; skipped checks count as passed because they do not
    /// block a merge.
    public init?(_ checks: [CICheck]) {
        guard !checks.isEmpty else { return nil }
        let failed = checks.count { $0.status == .failed }
        let pending = checks.count { $0.status == .pending }
        if failed > 0 {
            self = .failing(failed: failed, total: checks.count)
        } else if pending > 0 {
            self = .running(pending: pending, total: checks.count)
        } else {
            self = .passing(total: checks.count)
        }
    }
}

/// A review discussion on a line that nobody has resolved yet.
public struct ReviewThread: Equatable, Sendable {
    /// The host's own id for the thread, for resolving it or linking to it later. Empty when the host
    /// did not give one.
    public var id: String
    public var path: String
    /// Nil for a comment on the whole file.
    public var line: Int?
    /// The line has changed since. Whether the comment still applies is anyone's guess, so it is only
    /// counted: an agent would be chasing code that is gone.
    public var isOutdated: Bool
    /// Oldest first.
    public var comments: [Comment]

    public struct Comment: Equatable, Sendable {
        public var author: String
        public var body: String
        public var url: URL?
        public var createdAt: Date?

        public init(author: String, body: String, url: URL? = nil, createdAt: Date? = nil) {
            self.author = author
            self.body = body
            self.url = url
            self.createdAt = createdAt
        }
    }

    public init(id: String = "", path: String, line: Int?, isOutdated: Bool = false, comments: [Comment]) {
        self.id = id
        self.path = path
        self.line = line
        self.isOutdated = isOutdated
        self.comments = comments
    }
}
