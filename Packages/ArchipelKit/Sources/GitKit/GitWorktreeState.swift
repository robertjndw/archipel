import Foundation
import Observation

/// The last pull request answer for a worktree, with the branch it was asked for: after a branch
/// switch the old answer must not be shown, even before the next lookup.
public struct PullRequestLookup: Equatable, Sendable {
    public var branch: String
    /// After a failed lookup this is still the answer from before it: a dropped connection or an
    /// expired `gh` login says nothing about the pull request, and the badge should not blink away.
    public var pullRequest: GitPullRequest?
    public var checkedAt: ContinuousClock.Instant
    /// Lookups in a row that failed, for this branch.
    public var failures: Int
    /// The host had not worked out yet whether the pull request merges cleanly, so `pullRequest`
    /// says what was known before, if anything.
    public var isMergeabilityPending: Bool
    /// Why the last lookup failed. Nil after one that worked, and without a host to ask.
    public var problem: CodeHostProblem?

    public init(
        branch: String, pullRequest: GitPullRequest?, checkedAt: ContinuousClock.Instant, failures: Int = 0,
        isMergeabilityPending: Bool = false, problem: CodeHostProblem? = nil
    ) {
        self.branch = branch
        self.pullRequest = pullRequest
        self.checkedAt = checkedAt
        self.failures = failures
        self.isMergeabilityPending = isMergeabilityPending
        self.problem = problem
    }

    /// The host's answer filed for `branch`, with what `previous` knew filled in where the host is
    /// still working it out.
    ///
    /// GitHub looks for conflicts lazily and answers "unknown" for a while after every push to
    /// either branch. Shown as it comes, a conflict would blink away with each commit that lands on
    /// the base. While the head commit and the base are the ones the last answer was about, that
    /// answer most likely still holds, so it stays until the host has a new one.
    public static func answered(
        _ found: GitPullRequest?, branch: String, previous: PullRequestLookup?, checkedAt: ContinuousClock.Instant = .now
    ) -> PullRequestLookup {
        guard var found, found.state == .open, found.mergeability == .unknown else {
            return PullRequestLookup(branch: branch, pullRequest: found, checkedAt: checkedAt)
        }
        if let known = previous?.pullRequest, previous?.branch == branch, known.number == found.number,
           known.headCommit == found.headCommit, known.baseBranch == found.baseBranch {
            found.mergeability = known.mergeability
        }
        return PullRequestLookup(branch: branch, pullRequest: found, checkedAt: checkedAt, isMergeabilityPending: true)
    }

    public var answer: PullRequestFreshness.Answer {
        if failures > 0 { return .failed(repeatedly: failures > 1) }
        guard let pullRequest else { return .none }
        // A merged or closed PR's checks no longer matter, even when some never finished.
        let checksPending = if pullRequest.state == .open, case .running = pullRequest.checkSummary { true } else { false }
        return .found(isSettling: checksPending || isMergeabilityPending)
    }
}

/// What one refresh of a `GitWorktreeState` reads besides the status.
public struct GitRefreshRequest: Equatable, Sendable {
    /// Ask `git remote` although the last answer is recent. For a change to the repository's config, and
    /// for someone who just came to look.
    public var readsRemotes: Bool
    /// Look up the pull request when the last answer for the branch is at least this old; nil
    /// leaves it alone. See `PullRequestFreshness`.
    public var pullRequestAge: Duration?

    public init(readsRemotes: Bool = false, pullRequestAge: Duration? = nil) {
        self.readsRemotes = readsRemotes
        self.pullRequestAge = pullRequestAge
    }

    func merged(with other: GitRefreshRequest) -> GitRefreshRequest {
        let age: Duration? = switch (pullRequestAge, other.pullRequestAge) {
        case (let mine?, let theirs?): min(mine, theirs)
        case (let mine, let theirs): mine ?? theirs
        }
        return GitRefreshRequest(readsRemotes: readsRemotes || other.readsRemotes, pullRequestAge: age)
    }
}

/// What the states of one store share: the git client, the app's settings and the code host.
@MainActor
public final class GitStateEnvironment {
    let git: GitClient
    /// Whether line counts are wanted; a diff reads every changed file, so they cost more than the status.
    let countsLines: @MainActor () -> Bool
    /// Off means no lookups and no pull request shown anywhere. Read in views, so an observable
    /// setting behind it redraws them when it changes.
    let looksUpPullRequests: @MainActor () -> Bool
    var pullRequestBudget = PullRequestBudget()
    private let resolveCodeHost: @MainActor (URL) async -> (any CodeHost)?
    private var codeHosts: [URL: Task<(any CodeHost)?, Never>] = [:]

    /// `codeHost` replaces the search for a host, for tests; without it `searchPATH` is where `gh` is looked for.
    public init(
        git: GitClient = GitClient(),
        countsLines: @escaping @MainActor () -> Bool = { false },
        looksUpPullRequests: @escaping @MainActor () -> Bool = { false },
        searchPATH: @escaping @MainActor () async -> String = { "" },
        codeHost: (@MainActor (URL) async -> (any CodeHost)?)? = nil
    ) {
        self.git = git
        self.countsLines = countsLines
        self.looksUpPullRequests = looksUpPullRequests
        self.resolveCodeHost = codeHost ?? { _ in Self.defaultCodeHost(searchPATH: await searchPATH()) }
    }

    /// Every repository is treated as GitHub's as long as `gh` is installed, which also covers
    /// GitHub Enterprise, since gh works out the host from the remote by itself. GitLab would branch
    /// off here: a remote on gitlab.com or a host listed in glab's config would get a GitLab host
    /// instead, which is why the root is passed in even though nothing reads it yet.
    private static func defaultCodeHost(searchPATH: String) -> (any CodeHost)? {
        GitHubClient(searchPATH: searchPATH)
    }

    /// Resolved once per worktree when found: whether `gh` is installed does not change often enough
    /// to justify searching the PATH for every lookup.
    func codeHost(for root: URL) -> Task<(any CodeHost)?, Never> {
        if let task = codeHosts[root] { return task }
        let resolve = resolveCodeHost
        let task = Task { await resolve(root) }
        codeHosts[root] = task
        return task
    }

    /// A missing host is looked for again next time, since `gh` may be installed while the app runs.
    func forgetMissingCodeHost(_ task: Task<(any CodeHost)?, Never>) {
        codeHosts = codeHosts.filter { $0.value != task }
    }
}

/// Everything the app knows about one worktree's repository: the status, line counts, remotes,
/// pull request and the push, pull, fetch or commit running in it. The sidebar, the menus, the
/// sheets and the Changes tab all read this one object, and every git command any of them runs
/// refreshes it, so no two places can show two different answers.
@MainActor @Observable
public final class GitWorktreeState {
    public let root: URL
    /// The last status git gave. Kept when a later read fails, so a moment of index.lock does not
    /// empty the list or the sidebar row. Nil before the first read and for a folder that is not a
    /// repository.
    public private(set) var status: GitStatus?
    /// False once git said the folder is not (or no longer) a repository; nil until it was asked.
    public private(set) var isRepository: Bool?
    /// Whether a folder that is no repository to work in belongs to a bare one all the same.
    public private(set) var isBare = false
    /// Why the last read failed in a folder that is a repository.
    public private(set) var refreshError: String?
    /// Only kept while there are changes and `GitStateEnvironment.countsLines` says so.
    public private(set) var diffStat: GitDiffStat?
    /// The names of the configured remotes; nil until read.
    public private(set) var remotes: [String]?
    /// Where a push to each remote goes.
    private var pushURLs: [String: String] = [:]
    /// The branch `origin/HEAD` stands for, if the clone knows.
    private var defaultBranch: String?
    public private(set) var pullRequestLookup: PullRequestLookup?
    public private(set) var operation: GitOperation?
    /// How far `operation` is and that it can be stopped. Only set once it has taken a moment.
    public private(set) var transfer: GitTransfer?

    @ObservationIgnored private var transferTask: Task<Void, any Error>?
    @ObservationIgnored private let environment: GitStateEnvironment
    /// Told about every status read that was kept, for the host to follow the branch name.
    @ObservationIgnored var onStatusRead: ((GitStatus) -> Void)?
    /// Bumped by `invalidatePendingReads()`. A read that started under an older value is dropped.
    @ObservationIgnored private var generation = 0
    /// See `holdReads()`.
    @ObservationIgnored private var isHeld = false
    /// Reads run one after another, so a later one always lands after an earlier one. What is asked
    /// for while one runs is merged into the next.
    @ObservationIgnored private var pending: GitRefreshRequest?
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var diffStatCheckedAt: ContinuousClock.Instant?
    @ObservationIgnored private var remotesCheckedAt: ContinuousClock.Instant?
    /// The branch the running lookup was started for.
    @ObservationIgnored private var pullRequestInFlight: String?
    /// A lookup asked for while another ran for a different branch, or forced, with the age it asked for.
    @ObservationIgnored private var pullRequestQueued: Duration?

    /// Unlike the status, a diff reads every changed file. While the status stays the same the last
    /// count is reused for this long, so a huge generated file is not diffed on every poll.
    static let diffStatInterval = Duration.seconds(60)
    /// Remotes hardly ever change, and a change to the config asks for them by itself. This is for a
    /// repository nothing watches.
    static let remotesInterval = Duration.seconds(300)

    public init(root: URL, environment: GitStateEnvironment = GitStateEnvironment()) {
        self.root = root
        self.environment = environment
    }

    public var summary: GitSummary? {
        status.map { GitSummary($0, diffStat: diffStat) }
    }

    public var syncState: GitSyncState {
        GitSyncState(status: status, remotes: remotes, isBusy: operation != nil)
    }

    /// The pull request of the branch that is checked out. A lookup made for a branch the worktree
    /// has since switched away from does not count, and none counts while lookups are turned off.
    public var pullRequest: GitPullRequest? {
        guard environment.looksUpPullRequests(), let lookup = pullRequestLookup,
              let branch = status?.branch, lookup.branch == branch
        else { return nil }
        return lookup.pullRequest
    }

    /// Why `pullRequest` may be out of date, or nil. A single failure without a clear cause is not
    /// worth a word: the next lookup is a minute away, and a network that just woke up often fails once.
    public var pullRequestProblem: CodeHostProblem? {
        guard environment.looksUpPullRequests(), let lookup = pullRequestLookup, lookup.branch == status?.branch,
              let problem = lookup.problem, problem.needsUser || lookup.failures > 1
        else { return nil }
        return problem
    }

    /// Why no pull request ever shows here, if the user can do something about it.
    public var missingPullRequestProblem: CodeHostProblem? {
        guard pullRequest == nil, let problem = pullRequestProblem, problem.needsUser else { return nil }
        // gh asks for a sign-in before it looks at the remotes, so that one says nothing about where the
        // repository is.
        guard problem != .signedOut || pushURLs.values.contains(where: { GitRemote(remoteURL: $0)?.forge == .gitHub }) else { return nil }
        return problem
    }

    /// The page for opening a pull request from the current branch. Nil unless it is published, isn't the
    /// default branch, and was looked up without finding one.
    public var newPullRequestURL: URL? {
        guard environment.looksUpPullRequests(), let status, let branch = status.branch, let upstream = status.publishedUpstream,
              let lookup = pullRequestLookup, lookup.branch == branch, lookup.pullRequest == nil,
              let remote = remotes?.filter({ upstream.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }),
              let address = pushURLs[remote].flatMap(GitRemote.init(remoteURL:))
        else { return nil }
        let published = String(upstream.dropFirst(remote.count + 1))
        guard published != defaultBranch, defaultBranch != nil || !["main", "master"].contains(published) else { return nil }
        // Any host can be a GitHub Enterprise, and is one once gh has looked there.
        guard address.forge == .gitHub || (address.forge == .other && lookup.failures == 0) else { return nil }
        return address.newPullRequestURL(from: published)
    }

    /// The host of this worktree's change requests, for actions that talk to it directly, such as
    /// fetching CI logs; nil when there is none, for example without `gh`.
    public func codeHost() async -> (any CodeHost)? {
        let task = environment.codeHost(for: root)
        let host = await task.value
        if host == nil { environment.forgetMissingCodeHost(task) }
        return host
    }

    /// The checkout's conflicts with the base branch of `request`, fetched now.
    public func conflicts(with request: GitPullRequest) async throws -> BranchConflicts {
        guard let base = request.baseBranch else {
            throw GitError(message: String(localized: "\(request.host.displayName) didn't say which branch the pull request goes into."))
        }
        return try await environment.git.conflicts(withBase: base, in: root)
    }

    // MARK: Operations

    /// Claims the worktree for `operation`. False while another push, pull, fetch or commit runs
    /// there, from whichever part of the app started it; the caller then does nothing.
    public func begin(_ operation: GitOperation) -> Bool {
        guard self.operation == nil else { return false }
        self.operation = operation
        return true
    }

    public func end(_ operation: GitOperation) {
        if self.operation == operation { self.operation = nil }
    }

    /// Runs the operation that was begun. `work` is handed what to report its progress to.
    /// Throws `CancellationError` after `stopTransfer()`.
    public func runTransfer(
        showingAfter delay: Duration = .milliseconds(1500), _ work: @escaping @Sendable (@escaping @Sendable (GitRelayProgress) -> Void) async throws -> Void
    ) async throws {
        guard let operation else { return try await work { _ in } }
        // It reports far more often than anyone can read.
        let (updates, update) = AsyncStream.makeStream(of: GitRelayProgress.self, bufferingPolicy: .bufferingNewest(1))
        let task = Task { try await work { update.yield($0) } }
        let display = Task {
            try await Task.sleep(for: delay)
            try Task.checkCancellation()
            transfer = GitTransfer(operation)
            for await progress in updates {
                try Task.checkCancellation()
                transfer = GitTransfer(operation, progress: progress)
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        transferTask = task
        defer {
            display.cancel()
            transferTask = nil
            transfer = nil
        }
        do {
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            // What was cut off has its own words for it.
            throw task.isCancelled ? CancellationError() : error
        }
    }

    /// Leaves both sides as they were, or with commits no branch points to yet. What was staged for a
    /// commit stays staged.
    public func stopTransfer() { transferTask?.cancel() }

    // MARK: Reading

    /// Returns once a read that started after this call has landed.
    public func refresh(_ request: GitRefreshRequest = GitRefreshRequest()) async {
        pending = pending.map { $0.merged(with: request) } ?? request
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            startReading()
        }
    }

    /// For callers that do not wait.
    public func requestRefresh(_ request: GitRefreshRequest = GitRefreshRequest()) {
        Task { await refresh(request) }
    }

    /// For a change made in the app that a read already running cannot have seen, such as a branch
    /// switch: what that read brings back is dropped, and the next one is what counts.
    public func invalidatePendingReads() {
        generation += 1
    }

    /// Freezes the status until `releaseReads()`, for while the worktree's folder is being deleted.
    /// Refreshes asked for in between are skipped, and a read already running is thrown away.
    public func holdReads() {
        isHeld = true
        generation += 1
    }

    public func releaseReads() {
        isHeld = false
    }

    private func startReading() {
        guard reader == nil else { return }
        reader = Task {
            while let request = pending {
                pending = nil
                let served = waiters
                waiters = []
                await read(request)
                for waiter in served { waiter.resume() }
            }
            reader = nil
        }
    }

    private func read(_ request: GitRefreshRequest) async {
        guard !isHeld else { return }
        let generation = generation
        let git = environment.git
        let root = root
        let previous = status
        var read: GitStatus?
        var failure: String?
        var isRepository = true
        var isBare = false
        var hasAnswer = true
        let isFresh = diffStatCheckedAt.map { $0.duration(to: .now) < Self.diffStatInterval } ?? false
        // On another machine every question costs a round trip, so they all go in one. The lines are
        // counted along when they would be due anyway, going by what was there last time.
        let countsAlong = root.isRemote && !isFresh && previous?.changedFiles != 0 && environment.countsLines()
        var snapshot: GitClient.MachineSnapshot?
        do {
            if root.isRemote {
                snapshot = try await git.machineSnapshot(in: root, countsLines: countsAlong)
                read = snapshot?.status
            } else {
                read = try await git.status(in: root)
            }
        } catch {
            // The counting may be what took too long. The next read then goes without.
            if countsAlong { diffStatCheckedAt = .now }
            // A folder that is not a repository, or has vanished, throws as well as a repository
            // git could not read for a moment. A machine that can't be asked says neither.
            do {
                let kind = try await git.repositoryKind(of: root)
                isRepository = kind == .checkedOut
                isBare = kind == .bare
            } catch {
                hasAnswer = error is GitError
            }
            failure = error.localizedDescription
        }

        // A read that failed in a repository keeps the counts of the status it keeps.
        var diffStat = diffStat
        var countedLines = false
        if let read {
            if read.changedFiles > 0, environment.countsLines() {
                if countsAlong {
                    diffStat = snapshot?.diffStat
                    countedLines = true
                } else if !(isFresh && read == previous && (diffStat != nil || root.isRemote)) {
                    // Throws on an unborn branch, which leaves the line counts out and the file count in.
                    diffStat = try? await git.diffStat(in: root)
                    countedLines = true
                }
            } else {
                diffStat = nil
            }
        } else if !isRepository {
            diffStat = nil
        }

        var remotes: [GitConfiguredRemote]?
        var defaultBranch: String?
        let hasFreshRemotes = remotesCheckedAt.map { $0.duration(to: .now) < Self.remotesInterval } ?? false
        if let snapshot {
            remotes = snapshot.remotes
            defaultBranch = snapshot.defaultBranch
        } else if read != nil, request.readsRemotes || !hasFreshRemotes {
            // Nil when git couldn't be asked, which leaves what is known and asks again next time.
            remotes = try? await git.configuredRemotes(in: root)
            defaultBranch = remotes?.contains { $0.name == "origin" } == true ? await git.originDefaultBranch(in: root) : nil
        }

        guard generation == self.generation else { return }
        if countedLines { diffStatCheckedAt = .now }
        if let read {
            if status != read { status = read }
            if self.isRepository != true { self.isRepository = true }
            if refreshError != nil { refreshError = nil }
        } else if !isRepository {
            if status != nil { status = nil }
            if self.isBare != isBare { self.isBare = isBare }
            if self.isRepository != false { self.isRepository = false }
            if refreshError != nil { refreshError = nil }
        } else {
            // The folder is back, and why it can't be read must not stay hidden behind the old answer.
            if hasAnswer, self.isRepository == false { self.isRepository = nil }
            if refreshError != failure { refreshError = failure }
        }
        if self.diffStat != diffStat { self.diffStat = diffStat }
        if let remotes {
            remotesCheckedAt = .now
            let names = remotes.map(\.name)
            let urls = Dictionary(remotes.compactMap { remote in remote.pushURL.map { (remote.name, $0) } }) { first, _ in first }
            if self.remotes != names { self.remotes = names }
            if pushURLs != urls { pushURLs = urls }
            if self.defaultBranch != defaultBranch { self.defaultBranch = defaultBranch }
        }
        if let read { onStatusRead?(read) }
        if let age = request.pullRequestAge { lookUpPullRequest(minimumAge: age) }
    }

    /// A missing code host means no pull request. Any other failure keeps the one that was there.
    private func lookUpPullRequest(minimumAge: Duration) {
        guard environment.looksUpPullRequests() else {
            // Nobody would keep it up to date.
            if pullRequestLookup != nil { pullRequestLookup = nil }
            return
        }
        // No upstream is not enough to skip: `gh` matches the branch name, and a branch pushed
        // without `-u` (`git push origin HEAD`) can have a pull request all the same.
        guard let status, let branch = status.branch, status.upstream != nil || !(remotes ?? []).isEmpty else {
            // Runs with every poll for each worktree without a remote, and writing nil over nil
            // would still redraw the sidebar.
            if pullRequestLookup != nil { pullRequestLookup = nil }
            return
        }
        if let last = pullRequestLookup, last.branch == branch,
           !PullRequestFreshness.isDue(
               last.answer,
               age: last.checkedAt.duration(to: .now),
               hasUpstream: status.publishedUpstream != nil,
               requestedAge: minimumAge,
               isSparing: environment.pullRequestBudget.isSpent()
           ) {
            return
        }
        if let asked = pullRequestInFlight {
            // The running lookup answers for the branch it was started on. After a switch that
            // answer is filed under the old name, and without this nothing would ask again until
            // the next refresh that looks up pull requests. A forced lookup is queued even for the
            // same branch, since the running one may have asked just before the PR was opened.
            if asked != branch || minimumAge == .zero {
                pullRequestQueued = min(pullRequestQueued ?? minimumAge, minimumAge)
            }
            return
        }
        pullRequestInFlight = branch
        environment.pullRequestBudget.record()
        let codeHost = environment.codeHost(for: root)
        let root = root
        Task {
            let client = await codeHost.value
            var pullRequest: GitPullRequest?
            // Counts as a failure so a missing host backs off instead of being searched for every minute.
            var failed = client == nil
            var problem: CodeHostProblem?
            if let client {
                do {
                    pullRequest = try await client.changeRequest(in: root)
                } catch {
                    failed = true
                    problem = error as? CodeHostProblem ?? .failed(error.localizedDescription)
                }
            }
            if client == nil { environment.forgetMissingCodeHost(codeHost) }
            pullRequestInFlight = nil
            let queued = pullRequestQueued
            pullRequestQueued = nil
            let previous = pullRequestLookup.flatMap { $0.branch == branch ? $0 : nil }
            if failed {
                // Without a host there is nothing left to vouch for the old answer.
                pullRequestLookup = PullRequestLookup(
                    branch: branch, pullRequest: client == nil ? nil : previous?.pullRequest, checkedAt: .now,
                    failures: (previous?.failures ?? 0) + 1,
                    isMergeabilityPending: client != nil && previous?.isMergeabilityPending == true, problem: problem
                )
            } else {
                pullRequestLookup = .answered(pullRequest, branch: branch, previous: previous)
            }
            if let queued { lookUpPullRequest(minimumAge: queued) }
        }
    }

    /// A state frozen as given, for previews. Never runs git as long as nobody asks it to refresh.
    /// Not behind DEBUG: the app's UITests configuration compiles its previews against a release
    /// build of this package.
    public static func preview(
        root: URL,
        status: GitStatus?,
        isRepository: Bool? = true,
        refreshError: String? = nil,
        diffStat: GitDiffStat? = nil,
        remotes: [String]? = ["origin"],
        remoteURL: String? = nil,
        pullRequest: PullRequestLookup? = nil,
        operation: GitOperation? = nil,
        transfer: GitTransfer? = nil
    ) -> GitWorktreeState {
        let state = GitWorktreeState(root: root, environment: GitStateEnvironment(looksUpPullRequests: { true }))
        state.status = status
        state.isRepository = isRepository
        state.refreshError = refreshError
        state.diffStat = diffStat
        state.remotes = remotes
        state.pushURLs = Dictionary(uniqueKeysWithValues: (remotes ?? []).compactMap { name in remoteURL.map { (name, $0) } })
        state.pullRequestLookup = pullRequest
        state.operation = operation
        state.transfer = transfer
        return state
    }
}

/// The `GitWorktreeState` of every worktree, by the host's own id. Not observed: views reach a state
/// through `state(for:root:)` and observe the state itself.
@MainActor
public final class GitStateStore<ID: Hashable> {
    public let environment: GitStateEnvironment
    private var states: [ID: GitWorktreeState] = [:]
    /// Told about every status read a state kept, with the id it belongs to.
    public var onStatusRead: ((ID, GitStatus) -> Void)?

    public init(environment: GitStateEnvironment) {
        self.environment = environment
    }

    /// Made on first use. A worktree that moved gets a fresh state at its new path; whatever the old
    /// one held was about another folder.
    public func state(for id: ID, root: URL) -> GitWorktreeState {
        // Asked from view bodies, so the cheap comparison goes first.
        if let state = states[id], state.root == root || state.root.standardizedFileURL == root.standardizedFileURL { return state }
        let state = GitWorktreeState(root: root, environment: environment)
        state.onStatusRead = { [weak self] status in self?.onStatusRead?(id, status) }
        states[id] = state
        return state
    }

    /// Without making one.
    public func existingState(for id: ID) -> GitWorktreeState? {
        states[id]
    }

    public func forget(except ids: Set<ID>) {
        if !states.keys.allSatisfy(ids.contains) { states = states.filter { ids.contains($0.key) } }
    }

    /// Puts a `preview` state in place of the worktree's own.
    public func show(_ state: GitWorktreeState, for id: ID) {
        states[id] = state
    }
}
