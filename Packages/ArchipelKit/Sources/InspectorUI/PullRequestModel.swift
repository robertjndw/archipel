import Foundation
import GitKit
import Observation

/// Where the Pull Request tab sends feedback. The host maps it onto its own sessions.
public enum PullRequestSendTarget: Hashable, Sendable {
    case session(UUID)
    case newSession
}

/// An agent session the host can paste feedback into.
public struct PullRequestAgentTarget: Identifiable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    public var symbolName: String

    public init(id: UUID, title: String, symbolName: String) {
        self.id = id
        self.title = title
        self.symbolName = symbolName
    }
}

/// What the host lets the Pull Request tab do beyond showing the pull request. Without it the tab
/// is read-only: links open in the default browser and comments open their file at the top.
public struct PullRequestActions {
    /// The worktree's agent sessions that take prompts.
    public var agentTargets: [PullRequestAgentTarget]
    /// The title of the choice that starts a new agent session, such as "New Claude Session". Nil
    /// when no agent the host would start can take a prompt, which leaves the choice out.
    public var newSessionTitle: String?
    /// True from a send until its text is in the agent's prompt or has failed to get there, so a
    /// second click can't send twice.
    public var isSendingFeedback: Bool
    /// Goes up each time feedback has landed in an agent's prompt. The end of `isSendingFeedback`
    /// alone can also mean that it failed.
    public var deliveredFeedback: Int
    /// `threads` nil asks the host to fetch the unresolved threads itself; empty sends none.
    public var send: @MainActor (_ checks: [CICheck], _ threads: [ReviewThread]?, _ target: PullRequestSendTarget) -> Void
    public var openURL: @MainActor (_ url: URL) -> Void
    /// `line` is 1-based; nil for a comment on the whole file.
    public var openFileAtLine: @MainActor (_ url: URL, _ line: Int?) -> Void
    /// Archives the worktree. Nil when it can't be archived, like the primary checkout.
    public var archive: (@MainActor () -> Void)?
    /// Asks about removing the worktree, for one on another machine, which can't be archived. Nil
    /// for any other.
    public var remove: (@MainActor () -> Void)?
    /// Whether failing checks can be sent, the host's Fix Failing Checks feature. Off, the tab still
    /// shows the checks and sends review comments.
    public var sendsChecks: Bool
    /// Asks an agent to resolve the pull request's conflicts with its base, the host's Resolve
    /// Conflicts feature. Nil while that is off: the tab still shows the conflicts.
    public var resolveConflicts: (@MainActor (_ target: PullRequestSendTarget) -> Void)?

    public init(
        agentTargets: [PullRequestAgentTarget],
        newSessionTitle: String?,
        isSendingFeedback: Bool,
        deliveredFeedback: Int = 0,
        send: @escaping @MainActor (_ checks: [CICheck], _ threads: [ReviewThread]?, _ target: PullRequestSendTarget) -> Void,
        openURL: @escaping @MainActor (_ url: URL) -> Void,
        openFileAtLine: @escaping @MainActor (_ url: URL, _ line: Int?) -> Void,
        archive: (@MainActor () -> Void)? = nil,
        remove: (@MainActor () -> Void)? = nil,
        sendsChecks: Bool = true,
        resolveConflicts: (@MainActor (_ target: PullRequestSendTarget) -> Void)? = nil
    ) {
        self.agentTargets = agentTargets
        self.newSessionTitle = newSessionTitle
        self.isSendingFeedback = isSendingFeedback
        self.deliveredFeedback = deliveredFeedback
        self.send = send
        self.openURL = openURL
        self.openFileAtLine = openFileAtLine
        self.archive = archive
        self.remove = remove
        self.sendsChecks = sendsChecks
        self.resolveConflicts = resolveConflicts
    }
}

/// How a Send to Agent control offers its targets, the same way the sidebar's Fix Failing Checks
/// does: a single session gets the feedback straight away, several make the user pick, and with
/// none a new session starts.
enum PullRequestSendMenu: Equatable {
    case direct(PullRequestSendTarget)
    case choose(targets: [PullRequestAgentTarget], newSessionTitle: String?)

    /// Nil when there is nowhere to send to: no session takes prompts and no new one can be started.
    init?(targets: [PullRequestAgentTarget], newSessionTitle: String?) {
        if targets.count == 1, let target = targets.first {
            self = .direct(.session(target.id))
        } else if targets.isEmpty {
            guard newSessionTitle != nil else { return nil }
            self = .direct(.newSession)
        } else {
            self = .choose(targets: targets, newSessionTitle: newSessionTitle)
        }
    }

    /// Which of the tab's send controls show. Only an open pull request takes feedback: the host
    /// refuses the rest, since an agent can't push fixes to a merged or closed one.
    init?(pullRequest: GitPullRequest, actions: PullRequestActions?) {
        guard let actions, pullRequest.state == .open else { return nil }
        self.init(targets: actions.agentTargets, newSessionTitle: actions.newSessionTitle)
    }
}

enum PullRequestChecks {
    /// What needs the user first: failures, then checks still running, then the rest. Within a
    /// group the host's order is kept, which is usually its workflow order.
    static func sorted(_ checks: [CICheck]) -> [CICheck] {
        checks.enumerated()
            .sorted { lhs, rhs in
                let (l, r) = (rank(lhs.element.status), rank(rhs.element.status))
                return l != r ? l < r : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private static func rank(_ status: CICheck.Status) -> Int {
        switch status {
        case .failed: 0
        case .pending: 1
        // Skipped counts with passed, as in `CheckSummary`: neither blocks a merge.
        case .passed, .skipped: 2
        }
    }

    static func failed(_ checks: [CICheck]) -> [CICheck] {
        checks.filter { $0.status == .failed }
    }
}

/// What the status line and its ring show, and which checks get a row.
struct PullRequestOverview: Equatable {
    enum Phase: Equatable {
        /// An open pull request that conflicts with its base. It comes before every check phase:
        /// GitHub doesn't run `pull_request` workflows on a conflicting pull request, so its checks
        /// may be stale or missing, and nothing merges until the conflict is gone.
        case conflicts
        case noChecks, running, failing, passing, merged, closed
    }

    let phase: Phase
    let failed: Int
    let running: Int
    /// Includes skipped checks, as in `CheckSummary`.
    let passed: Int
    /// Failed and running checks, always listed. Empty once merged or closed.
    let needingAttention: [CICheck]
    /// The rest, hidden until the status line is clicked.
    let settled: [CICheck]
    private let baseBranch: String?
    /// What keeps an open pull request from merging, whatever its checks say.
    private let review: String?

    init(_ pullRequest: GitPullRequest) {
        let checks = PullRequestChecks.sorted(pullRequest.checks)
        failed = checks.count { $0.status == .failed }
        running = checks.count { $0.status == .pending }
        passed = checks.count - failed - running
        baseBranch = pullRequest.baseBranch
        review = switch pullRequest.reviewDecision {
        case .changesRequested where pullRequest.state == .open: String(localized: "Changes requested")
        case .reviewRequired where pullRequest.state == .open: String(localized: "Review required")
        default: nil
        }
        phase = switch pullRequest.state {
        case .merged: .merged
        case .closed: .closed
        case .open where pullRequest.hasConflicts: .conflicts
        case .open:
            switch pullRequest.checkSummary {
            case .failing: .failing
            case .running: .running
            case .passing: .passing
            case nil: .noChecks
            }
        }
        let isOpen = pullRequest.state == .open
        needingAttention = isOpen ? checks.filter { $0.status == .failed || $0.status == .pending } : []
        settled = isOpen ? checks.filter { $0.status == .passed || $0.status == .skipped } : checks
    }

    var total: Int { failed + running + passed }

    var title: String {
        switch phase {
        case .conflicts: baseBranch.map { String(localized: "Conflicts with \($0)") } ?? String(localized: "Has conflicts")
        case .noChecks: String(localized: "No checks")
        case .running: running == 1 ? String(localized: "1 check running") : String(localized: "\(running) checks running")
        case .failing: failed == 1 ? String(localized: "1 check failing") : String(localized: "\(failed) checks failing")
        case .passing: String(localized: "All checks passed")
        case .merged: baseBranch.map { String(localized: "Merged into \($0)") } ?? String(localized: "Merged")
        case .closed: String(localized: "Closed without merging")
        }
    }

    /// The review it waits for and the counts missing from the title, such as "1 running · 4 passed".
    var detail: String? {
        let parts = [review, checkDetail].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var checkDetail: String? {
        guard total > 0 else { return nil }
        if phase == .passing { return total == 1 ? String(localized: "1 check") : String(localized: "\(total) checks") }
        if passed == total { return String(localized: "All checks passed") }
        var parts: [String] = []
        if failed > 0, phase != .failing { parts.append(String(localized: "\(failed) failed")) }
        if running > 0, phase != .running { parts.append(String(localized: "\(running) running")) }
        if passed > 0 { parts.append(String(localized: "\(passed) passed")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// What the button at the bottom of the tab does.
enum PullRequestNextStep: Equatable {
    /// Sends only the conflicts. Checks don't run on a conflicting pull request, so their failures
    /// may be stale, and comments are best addressed on top of the merged code.
    case resolveConflicts
    /// Also sends the open review comments, so the agent can fix both in one push.
    case fixChecks(Int)
    case addressComments(Int)

    init?(hasConflicts: Bool = false, failedChecks: Int, comments: Int) {
        if hasConflicts {
            self = .resolveConflicts
        } else if failedChecks > 0 {
            self = .fixChecks(failedChecks)
        } else if comments > 0 {
            self = .addressComments(comments)
        } else {
            return nil
        }
    }

    var title: String {
        switch self {
        case .resolveConflicts: String(localized: "Resolve Conflicts")
        case .fixChecks(let count): count == 1 ? String(localized: "Fix Failing Check") : String(localized: "Fix \(count) Failing Checks")
        case .addressComments(let count): count == 1 ? String(localized: "Address Comment") : String(localized: "Address \(count) Comments")
        }
    }

    var help: String {
        switch self {
        case .resolveConflicts: String(localized: "Pastes the conflicting files and how to resolve them into the agent's prompt. You press Return to send.")
        case .fixChecks: String(localized: "Pastes the failing logs and open review comments into the agent's prompt. You press Return to send.")
        case .addressComments: String(localized: "Pastes the open review comments into the agent's prompt. You press Return to send.")
        }
    }
}

/// The button at the bottom of the tab: send feedback while the pull request is open, archive the
/// worktree once it is merged, or remove it where it can't be archived.
enum PullRequestBottomBar: Equatable {
    case nextStep(PullRequestNextStep, PullRequestSendMenu)
    case archive
    case remove

    init?(state: GitPullRequest.State, step: PullRequestNextStep?, menu: PullRequestSendMenu?, canArchive: Bool, canRemove: Bool = false) {
        if let step, let menu {
            self = .nextStep(step, menu)
        } else if state == .merged, canArchive {
            self = .archive
        } else if state == .merged, canRemove {
            self = .remove
        } else {
            return nil
        }
    }

    /// Ignores the counts, so the transition only plays when one button replaces the other.
    var kind: Kind {
        switch self {
        case .nextStep: .nextStep
        case .archive: .archive
        case .remove: .remove
        }
    }

    enum Kind { case nextStep, archive, remove }
}

extension CICheck {
    /// Such as "2m 14s". Nil while running and for anything under a second, like skipped checks.
    var durationText: String? {
        guard let startedAt, let completedAt, completedAt.timeIntervalSince(startedAt) >= 1 else { return nil }
        return Duration.seconds(completedAt.timeIntervalSince(startedAt))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
    }
}

extension ReviewThread {
    /// `path:line`, or the path alone for a comment on the whole file.
    var location: String {
        line.map { "\(path):\($0)" } ?? path
    }

    /// `location` without the folders, which don't fit in the inspector.
    var shortLocation: String {
        let name = (path as NSString).lastPathComponent
        return line.map { "\(name):\($0)" } ?? name
    }

    /// Answers after the first comment.
    var replyCount: Int { max(0, comments.count - 1) }

    /// Only a thread the host gave an id can be resolved.
    var isResolvable: Bool { !id.isEmpty }
}

/// Where the tab reads review threads from and resolves them. Previews and tests pass their own,
/// so neither runs gh.
struct ReviewThreadSource {
    var load: @MainActor (GitPullRequest) async throws -> [ReviewThread]
    var resolve: @MainActor (ReviewThread, GitPullRequest) async throws -> Void
    /// Nil keeps previews and tests from seeing each other's threads.
    var memory: ReviewThreadMemory? = nil

    @MainActor
    static func live(_ git: GitWorktreeState) -> ReviewThreadSource {
        let root = git.root
        return ReviewThreadSource(
            load: { request in
                try await host(of: git).unresolvedReviewThreads(of: request, in: root)
            },
            resolve: { thread, request in
                try await host(of: git).resolveReviewThread(thread, of: request, in: root)
            },
            memory: .shared
        )
    }

    @MainActor
    private static func host(of git: GitWorktreeState) async throws -> any CodeHost {
        guard let host = await git.codeHost() else {
            throw GitError(message: String(localized: "Couldn't reach the pull request's host. Make sure its command line tool (gh for GitHub) is installed."))
        }
        return host
    }
}

/// The threads last listed for each pull request, so coming back to one shows them at once
/// instead of an empty section. Kept in memory only. The tab still loads on every visit, so a
/// stale list is replaced as soon as the host answers.
@MainActor
final class ReviewThreadMemory {
    static let shared = ReviewThreadMemory()

    private var kept: [URL: [ReviewThread]] = [:]

    subscript(request: GitPullRequest) -> [ReviewThread]? {
        get { kept[request.url] }
        set { kept[request.url] = newValue }
    }
}

/// The unresolved review threads of the pull request on screen, with resolving done optimistically.
@MainActor @Observable
final class ReviewThreadsModel {
    /// The ones to act on. Nil until the first load succeeds, unless the pull request's threads were
    /// remembered.
    var threads: [ReviewThread]? { unresolved?.filter { !$0.isOutdated } }
    /// Unresolved threads on lines that have changed since. Still open, and still in the way of a merge
    /// where the host wants every conversation resolved.
    var outdatedCount: Int { unresolved?.count(where: \.isOutdated) ?? 0 }
    private var unresolved: [ReviewThread]?
    /// The last load's failure. Threads from an earlier load stay listed under it.
    private(set) var loadError: String?
    private(set) var isLoading = false

    @ObservationIgnored private let source: ReviewThreadSource
    /// Counts loads, so only the newest one's answer is shown.
    @ObservationIgnored private var generation = 0
    /// Threads hidden because they are being or have been resolved, with the generation current at
    /// the time. A load that started before a thread was resolved can still answer with it, and
    /// must not bring it back.
    @ObservationIgnored private var hidden: [String: Int] = [:]
    @ObservationIgnored private var resolving: Set<String> = []

    init(source: ReviewThreadSource, showing request: GitPullRequest? = nil) {
        self.source = source
        unresolved = request.flatMap { source.memory?[$0] }
    }

    func load(_ request: GitPullRequest) async {
        generation += 1
        let started = generation
        isLoading = true
        defer { if started == generation { isLoading = false } }
        do {
            let fetched = try await source.load(request)
            guard started == generation else { return }
            unresolved = fetched.filter { thread in
                if resolving.contains(thread.id) { return false }
                guard let hiddenAt = hidden[thread.id] else { return true }
                // A thread someone reopened on the host shows again with the next load after it.
                return hiddenAt < started
            }
            loadError = nil
            source.memory?[request] = unresolved
        } catch {
            guard started == generation, !(error is CancellationError) else { return }
            loadError = error.localizedDescription
        }
    }

    /// Takes the thread off the list at once and puts it back if the host refuses. Returns the
    /// problem to show in that case.
    func resolve(_ thread: ReviewThread, of request: GitPullRequest) async -> String? {
        guard thread.isResolvable, !resolving.contains(thread.id),
              let index = unresolved?.firstIndex(where: { $0.id == thread.id })
        else { return nil }
        resolving.insert(thread.id)
        hidden[thread.id] = generation
        unresolved?.remove(at: index)
        source.memory?[request] = unresolved
        do {
            try await source.resolve(thread, request)
            resolving.remove(thread.id)
            hidden[thread.id] = generation
            return nil
        } catch {
            resolving.remove(thread.id)
            hidden[thread.id] = nil
            if let unresolved, !unresolved.contains(where: { $0.id == thread.id }) {
                self.unresolved?.insert(thread, at: min(index, unresolved.count))
                source.memory?[request] = self.unresolved
            }
            return String(localized: "Couldn't resolve the review comment on \(thread.location). \(error.localizedDescription)")
        }
    }
}

/// Where the tab lists the files that conflict with the base branch. Previews and tests pass their
/// own, so neither fetches.
struct ConflictSource {
    var load: @MainActor (GitPullRequest) async throws -> [String]

    @MainActor
    static func live(_ git: GitWorktreeState) -> ConflictSource {
        ConflictSource(load: { request in try await git.conflicts(with: request).files })
    }
}

/// The files of the local checkout that conflict with the pull request's base branch.
@MainActor @Observable
final class ConflictsModel {
    /// Nil until the first load succeeds. Relative to the repository's top.
    private(set) var files: [String]?
    /// The last load's failure. Files from an earlier load stay listed under it.
    private(set) var loadError: String?
    private(set) var isLoading = false

    @ObservationIgnored private let source: ConflictSource
    /// Counts loads, so only the newest one's answer is shown.
    @ObservationIgnored private var generation = 0

    init(source: ConflictSource) {
        self.source = source
    }

    func load(_ request: GitPullRequest) async {
        generation += 1
        let started = generation
        guard request.hasConflicts else {
            // Every load fetches the base branch, so there is nothing to ask once the host says
            // the pull request merges. Bumping the generation drops a load still on its way.
            files = nil
            loadError = nil
            isLoading = false
            return
        }
        isLoading = true
        defer { if started == generation { isLoading = false } }
        do {
            let fetched = try await source.load(request)
            guard started == generation else { return }
            files = fetched
            loadError = nil
        } catch {
            guard started == generation, !(error is CancellationError) else { return }
            loadError = error.localizedDescription
        }
    }
}
