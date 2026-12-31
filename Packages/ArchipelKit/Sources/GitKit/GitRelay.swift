import Foundation
import RemoteFolderKit
import Synchronization

/// Fetch, pull and push for a repository on another machine, done by this Mac.
///
/// The machine never gets a credential. Commits travel between it and a bare repository here
/// (`GitRelayStore`) as git bundles, through the commands the app runs there anyway, and this Mac
/// talks to the server.
///
/// The machine decides what is in the commits and what its remotes are called. Beyond that it gets
/// nothing done here: an address is only used once the owner approved it, no config or hook of
/// the machine's is ever used on this side, and what it sends is checked by git and limited in size.
///
/// A connection lost halfway leaves both sides as they were or with objects no ref points to.
/// Refs only move once everything they need is there, so an operation can simply be repeated.
public final class GitRelay: Sendable {
    /// Sizes in bytes.
    struct Limits: Sendable {
        /// What one push may bring from a machine. The server has to be sent it all as well.
        var incoming = 2 << 30
        /// What a relay may grow to before it is made anew.
        var relay = 30 << 30
        /// The most sent to a machine in one command. It is held in memory.
        var piece = 16 << 20
    }

    private struct Key: Hashable {
        var machine: UUID
        var repository: String
    }

    private let root: URL
    private let limits: Limits
    private let environment: [String: String]
    private let approved: Mutex<Set<GitRelayApproval>>
    private let running = KeyedLock<Key>()
    /// What packs up a relay in the background, or waits to.
    private let tidying = Mutex<[Key: Task<Void, Never>]>([:])
    private let tidy: @Sendable (GitRelayStore) async throws -> Void
    /// How many operations have ended on each machine. Which repository one is about is only known
    /// once the machine has answered.
    private let finished = Mutex<[UUID: Int]>([:])

    /// `root` is a folder of the app's own that nothing else cleans up. All in it can be fetched again.
    public convenience init(root: URL, approvals: [GitRelayApproval] = []) {
        self.init(root: root, approvals: approvals, limits: Limits(), environment: [:])
    }

    /// `environment` is for tests, which stand in for ssh that way, and so is `tidy`.
    init(
        root: URL, approvals: [GitRelayApproval] = [], limits: Limits, environment: [String: String],
        tidy: @escaping @Sendable (GitRelayStore) async throws -> Void = { try await $0.tidy() }
    ) {
        self.root = root
        self.limits = limits
        self.environment = environment
        self.tidy = tidy
        approved = Mutex(Set(approvals))
    }

    // MARK: Approvals

    /// To be stored by the app and passed to `init` the next time.
    public var approvals: [GitRelayApproval] {
        approved.withLock { $0 }.sorted {
            ($0.machine.uuidString, $0.repository, $0.remote, $0.address.description) < ($1.machine.uuidString, $1.repository, $1.remote, $1.address.description)
        }
    }

    /// Takes the value from `GitRelayError.addressNotApproved`, once the owner has seen the address and
    /// agreed. The remote's address from before is no longer approved then.
    public func approve(_ approval: GitRelayApproval) {
        approved.withLock { approved in
            approved = approved.filter { !approval.replaces($0) }
            approved.insert(approval)
        }
    }

    /// What `approval` would replace: the address the same remote had when the owner was last asked.
    public func earlierAddress(than approval: GitRelayApproval) -> GitRelayAddress? {
        approved.withLock { $0.first(where: approval.replaces) }?.address
    }

    public func revoke(_ approval: GitRelayApproval) { approved.withLock { _ = $0.remove(approval) } }

    // MARK: Operations

    /// Like `GitClient.fetch(in:userInitiated:)`. Without `userInitiated` nothing can ask for
    /// anything, and the first fetch of a repository, which can be a long download, is left for the
    /// user to start. When there is nothing new, that is one round trip to the machine and one
    /// connection to the server.
    public func fetch(in folder: URL, userInitiated: Bool = false, progress: (@Sendable (GitRelayProgress) -> Void)? = nil) async throws {
        try await withRepository(folder, withStatus: false) { place, survey in
            guard case let .remote(remote) = try survey.fetchSource() else { return }
            _ = try await self.fetch(from: remote, for: survey, in: place, isAttended: userInitiated, wantsStatus: false, progress: progress)
        }
    }

    /// Like `GitClient.pull(in:)`: fetches, then fast-forwards over there or explains why not.
    public func pull(in folder: URL, progress: (@Sendable (GitRelayProgress) -> Void)? = nil) async throws {
        try await withRepository(folder, withStatus: true) { place, survey in
            guard survey.branch != nil else {
                throw GitError(message: String(localized: "HEAD is detached. Check out a branch before pulling."))
            }
            guard let upstream = survey.status.upstream else {
                if let pending = survey.status.pendingUpstream {
                    throw GitError(message: String(localized: "\(pending) doesn't exist yet, so there is nothing to pull. Publish the branch first."))
                }
                throw GitError(message: survey.status.goneUpstream.map(Self.goneUpstreamMessage) ?? String(localized: "This branch has no upstream to pull from."))
            }
            var after = survey.status
            if case let .remote(remote) = try survey.fetchSource() {
                after = try await self.fetch(from: remote, for: survey, in: place, isAttended: true, wantsStatus: true, progress: progress) ?? after
            }
            // The fetch can be what finds the branch deleted. See `GitClient.pull`.
            if let gone = after.goneUpstream ?? after.pendingUpstream { throw GitError(message: Self.goneUpstreamMessage(gone)) }
            guard after.behind > 0 else { return }
            guard after.ahead == 0 else {
                throw GitError(message: String(localized: "This branch and \(upstream) have diverged (\(after.ahead) ahead, \(after.behind) behind), so it can't be fast-forwarded. Rebase or merge in a terminal."))
            }
            let output = try await GitProcess.run(["merge", "--ff-only", "@{upstream}"], in: folder, readOnly: false, reach: .anyMachine)
            guard output.status == 0 else { throw GitError(command: "git merge", output: output) }
        }
    }

    /// Like `GitClient.push(in:)`: one branch, never forced, and published to `GitClient.publishRemote`
    /// when it has no upstream yet. The repository's pre-push hook runs, on the machine.
    ///
    /// Throws before anything is sent when the machine has another branch out than `expected`, or would
    /// have it go elsewhere.
    public func push(in folder: URL, expecting expected: GitPushExpectation, progress: (@Sendable (GitRelayProgress) -> Void)? = nil) async throws {
        try await withRepository(folder, withStatus: true) { place, survey in
            guard let branch = survey.branch else {
                throw GitError(message: String(localized: "HEAD is detached. Check out a branch before pushing."))
            }
            guard let commit = survey.head else {
                throw GitError(message: String(localized: "This branch has no commits to push yet."))
            }
            let plan = try survey.pushPlan(for: branch)
            try Self.check(plan, of: branch, survey, is: expected)
            let address = try self.approvedAddress(of: plan.remote, forPush: true, for: survey, on: place.machine)
            let store = try await self.store(for: survey, on: place.machine, isAttended: true)
            let tracking = survey.trackingBranches(of: plan.remote)

            // Without a common commit the machine would have to send the whole history, which the
            // server has as well and is usually faster at.
            var known = try await store.commits(among: Self.likelyBases(survey, plan))
            if known.isEmpty, !tracking.isEmpty {
                try await self.fetchFromServer(address, branches: nil, withTags: false, into: store, isAttended: true, progress: progress)
                known = try await store.commits(among: Self.likelyBases(survey, plan))
            }
            let isHere = try await store.hasAll(of: commit)
            if !isHere || survey.hasPushHook {
                try await self.take(commit, of: branch, for: plan, known: known, sends: !isHere, from: place, survey, into: store, tracked: tracking[plan.destination], progress: progress)
            }

            progress?(.toServer(nil))
            let output = try await Self.ask(address, from: store, isAttended: true, onStderr: Self.reader(.push, progress), showsProgress: progress != nil) {
                GitClient.stallOptions + ["push", progress == nil ? "--no-progress" : "--progress", "--no-verify", "--", $0, "\(commit):refs/heads/\(plan.destination.text)"]
            }
            guard output.status == 0 else { throw GitError(command: "git push", output: GitRelayPushProgress.withoutProgress(output)) }
            _ = try? await store.git(["update-ref", GitRelayStore.serverBranches(address) + plan.destination.text, commit])

            let isFollowed = survey.followedBranches(of: plan.remote)?.contains(plan.destination) != false
            let updates = isFollowed && tracking[plan.destination] != commit
            if updates || plan.setsUpstream {
                try await self.recordPush(of: commit, branch, plan, updatesTracking: updates, in: place)
            }
            self.tidyLater(store, Key(machine: place.machine, repository: survey.repository))
        }
    }

    /// The machine can say that the branch goes to its upstream, and separately where that is.
    private static func check(_ plan: GitRelaySurvey.PushPlan, of branch: GitRelayName, _ survey: GitRelaySurvey, is expected: GitPushExpectation) throws {
        guard expected.branch?.utf8.elementsEqual(branch.text.utf8) == true else {
            throw GitError(message: String(localized: "The machine is now on the branch \(branch.text), so nothing was pushed. Check it and push again."))
        }
        let destination = "\(plan.remote.text)/\(plan.destination.text)"
        guard survey.status.publishedUpstream == expected.upstream, plan.destination == branch || destination.utf8.elementsEqual((expected.upstream ?? "").utf8) else {
            throw GitError(message: String(localized: "The machine now has \(branch.text) go to \(destination), which isn't what was shown here, so nothing was pushed. Check it and push again."))
        }
    }

    /// Like `GitClient.fetch(branch:from:in:timeout:)`, for before a worktree is made from that branch.
    public func fetch(branch: String, from remote: String, in repository: URL, timeout: Duration? = nil) async throws {
        guard let branch = GitRelayName(branch), let remote = GitRelayName(remote) else {
            throw GitError(message: String(localized: "Archipel can't work with the name of this branch."))
        }
        try await Self.limited(to: timeout, orThrow: GitError(message: String(localized: "Fetching \(branch.text) from \(remote.text) took too long."))) {
            try await self.withRepository(repository, withStatus: false) { place, survey in
                let address = try self.approvedAddress(of: remote, forPush: false, for: survey, on: place.machine)
                let store = try await self.store(for: survey, on: place.machine, isAttended: true)
                try await self.fetchFromServer(address, branches: [branch], withTags: false, into: store, isAttended: false, progress: nil)
                guard let commit = try await store.branches(at: GitRelayStore.serverBranches(address))[branch] else { throw RemoteCommandError.unexpectedAnswer }
                guard survey.trackingBranches(of: remote)[branch] != commit else { return }
                _ = try await self.deliver(Delivery(remote: remote, updates: [branch: commit]), from: address, in: store, to: place, survey, wantsStatus: false, progress: nil)
            }
        }
    }

    // MARK: Removing

    /// Forgets a project: its commits here and what was approved for it. `repository` is the folder
    /// of its main checkout. Waits for an operation that is running.
    public func remove(repository: URL) async throws {
        guard let place = RemotePath(repository) else { throw RemoteFolderError() }
        approved.withLock { $0 = $0.filter { $0.machine != place.machine || $0.repository != place.absolutePath } }
        let key = Key(machine: place.machine, repository: place.absolutePath)
        try await acquire(key)
        defer { running.release(key) }
        for isSHA256 in [false, true] {
            try Self.removeFolder(GitRelayStore.folder(root: root, machine: place.machine, repository: place.absolutePath, isSHA256: isSHA256))
        }
    }

    /// Forgets all projects on a machine. Waits for what still runs: without the machine it fails soon.
    public func remove(machine: UUID) async throws {
        approved.withLock { $0 = $0.filter { $0.machine != machine } }
        // Git may be packing in there, and a folder that is being written to can't be deleted.
        let keys = Set(tidying.withLock { Array($0.keys) } + running.keys).filter { $0.machine == machine }
        var held: [Key] = []
        defer { held.forEach(running.release) }
        // Always in the same order, or two calls could wait for each other.
        for key in keys.sorted(by: { $0.repository < $1.repository }) {
            try await acquire(key)
            held.append(key)
        }
        try Self.removeFolder(GitRelayStore.folder(root: root, machine: machine))
    }

    private static func removeFolder(_ folder: URL) throws {
        do { try FileManager.default.removeItem(at: folder) } catch CocoaError.fileNoSuchFile {}
    }

    // MARK: Around every operation

    private func withRepository(_ folder: URL, withStatus: Bool, _ work: (RemotePath, GitRelaySurvey) async throws -> Void) async throws {
        guard let place = RemotePath(folder) else { throw RemoteFolderError() }
        let before = finished.withLock { $0[place.machine] }
        var survey = try await GitRelaySurvey.take(in: place, withStatus: withStatus)
        let key = Key(machine: place.machine, repository: survey.repository)
        try await acquire(key)
        defer {
            finished.withLock { $0[place.machine, default: 0] += 1 }
            running.release(key)
        }
        if finished.withLock({ $0[place.machine] }) != before {
            // What was just found out can be from before the other operation.
            survey = try await GitRelaySurvey.take(in: place, withStatus: withStatus)
            guard survey.repository == key.repository else { throw RemoteCommandError.unexpectedAnswer }
        }
        try await work(place, survey)
    }

    /// Whether an operation runs for `repository`, with at least that many in line behind it.
    func isBusy(_ repository: URL, waiting count: Int = 0) -> Bool {
        guard let place = RemotePath(repository), let line = running.waiting(for: Key(machine: place.machine, repository: place.absolutePath)) else { return false }
        return line >= count
    }

    func approvedAddress(of remote: GitRelayName, forPush: Bool, for survey: GitRelaySurvey, on machine: UUID) throws -> GitRelayAddress {
        let address = try survey.address(of: remote, forPush: forPush)
        let approval = GitRelayApproval(
            machine: machine, repository: survey.repository, remote: remote.text,
            isForPushOnly: forPush && (try? survey.address(of: remote, forPush: false)) != address, address: address
        )
        guard approved.withLock({ $0.contains(approval) }) else { throw GitRelayError.addressNotApproved(approval) }
        return address
    }

    private func store(for survey: GitRelaySurvey, on machine: UUID, isAttended: Bool) async throws -> GitRelayStore {
        let store = GitRelayStore(root: root, machine: machine, repository: survey.repository, isSHA256: survey.isSHA256, environment: environment)
        if store.exists {
            store.removeLeftovers()
            guard try await store.size() > limits.relay else { return store }
            guard isAttended else { throw GitRelayError.tooLarge(limit: limits.relay) }
            try Self.removeFolder(store.folder)
        }
        guard isAttended else { throw GitRelayError.neverFetched }
        try await store.create()
        var root = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
        return store
    }

    /// Packs up what many small fetches left. Nobody has to wait for it: whoever comes next stops it.
    private func tidyLater(_ store: GitRelayStore, _ key: Key) {
        tidying.withLock { tidying in
            tidying[key]?.cancel()
            tidying[key] = Task.detached(priority: .utility) { [running, tidy] in
                guard (try? await running.acquire(key)) != nil else { return }
                defer { running.release(key) }
                if store.exists, !Task.isCancelled { try? await tidy(store) }
            }
        }
    }

    /// For everything but tidying.
    private func acquire(_ key: Key) async throws {
        tidying.withLock { $0.removeValue(forKey: key) }?.cancel()
        try await running.acquire(key)
    }

    // MARK: Fetching

    /// Returns the branch's new status if it was asked for and anything went to the machine.
    private func fetch(
        from remote: GitRelayName, for survey: GitRelaySurvey, in place: RemotePath, isAttended: Bool, wantsStatus: Bool,
        progress: (@Sendable (GitRelayProgress) -> Void)?
    ) async throws -> GitStatus? {
        let address = try approvedAddress(of: remote, forPush: false, for: survey, on: place.machine)
        let store = try await store(for: survey, on: place.machine, isAttended: isAttended)
        let followed = survey.followedBranches(of: remote)
        try await fetchFromServer(
            address, branches: followed, withTags: true, into: store, isAttended: isAttended, lane: isAttended ? .network : .background, progress: progress
        )

        let there = survey.trackingBranches(of: remote).filter { followed?.contains($0.key) != false }
        let here = try await store.branches(at: GitRelayStore.serverBranches(address)).filter { followed?.contains($0.key) != false }
        let tags = try await store.tags()
        let delivered = store.deliveredTags()
        let delivery = Delivery(
            remote: remote, updates: here.filter { there[$0.key] != $0.value }, deletions: there.keys.filter { here[$0] == nil },
            tags: tags.filter { !delivered.contains(Substring($0.line)) }
        )
        guard !delivery.isEmpty else { return nil }
        let status = try await deliver(delivery, from: address, in: store, to: place, survey, wantsStatus: wantsStatus, progress: progress)
        if !delivery.tags.isEmpty { try store.setDeliveredTags(tags) }
        tidyLater(store, Key(machine: place.machine, repository: survey.repository))
        return status
    }

    private func fetchFromServer(
        _ address: GitRelayAddress, branches: Set<GitRelayName>?, withTags: Bool, into store: GitRelayStore, isAttended: Bool,
        lane: GitProcess.Lane = .network, progress: (@Sendable (GitRelayProgress) -> Void)?
    ) async throws {
        progress?(.fromServer(nil))
        let prefix = GitRelayStore.serverBranches(address)
        let refspecs = branches.map { $0.map(\.text).sorted().map { "+refs/heads/\($0):\(prefix)\($0)" } } ?? ["+refs/heads/*:\(prefix)*"]
        // As patient as `GitClient` is with each.
        let stall = branches != nil && !withTags ? ["-c", "http.lowSpeedLimit=1000", "-c", "http.lowSpeedTime=15"] : GitClient.stallOptions
        let output = try await Self.ask(address, from: store, isAttended: isAttended, lane: lane, onStderr: Self.reader(.fetch, progress), showsProgress: progress != nil) {
            stall + ["fetch", progress == nil ? "--quiet" : "--progress", "--prune", "--no-write-fetch-head"] + (withTags ? [] : ["--no-tags"]) + ["--", $0] + refspecs
        }
        guard output.status == 0 else { throw GitError(command: "git fetch", output: GitRelayPushProgress.withoutProgress(output)) }
        progress?(.fromServer(1))
    }

    /// Runs a fetch or push with the server at `address`. No redirect is followed, see
    /// `GitRelayStore.hardening`, but GitLab sends everyone on who leaves out the `.git`, and that is
    /// the same place on the same server.
    private static func ask(
        _ address: GitRelayAddress, from store: GitRelayStore, isAttended: Bool, lane: GitProcess.Lane = .network, onStderr: (@Sendable (Data) -> Void)?,
        showsProgress: Bool, _ arguments: (String) -> [String]
    ) async throws -> GitProcess.Output {
        let environment = await sshEnvironment(isAttended: isAttended, store).merging(showsProgress ? ["LC_ALL": "C"] : [:]) { $1 }
        for spelling in [address.description, address.withSuffix].compactMap(\.self) {
            let output = try await store.git(arguments(spelling), environment: environment, lane: lane, onStderr: onStderr)
            guard output.status != 0 else { return output }
            // The second one is only a guess, and that nothing is there says less than the redirect.
            let isGuess = spelling != address.description
            guard output.stderr.contains(#/returned error: 3\d\d/#) || (isGuess && output.stderr.contains("not found")) else { return output }
        }
        throw GitRelayError.moved(address)
    }

    private enum Transfer { case fetch, push }

    private static func reader(_ transfer: Transfer, _ progress: (@Sendable (GitRelayProgress) -> Void)?) -> (@Sendable (Data) -> Void)? {
        guard let progress else { return nil }
        switch transfer {
        case .fetch:
            let parser = Mutex(CloneProgressParser())
            // The last twentieth of a clone is its checkout.
            return { chunk in
                if let update = parser.withLock({ $0.feed(chunk) }) { progress(.fromServer(min(1, update.fraction / 0.95))) }
            }
        case .push:
            let parser = Mutex(GitRelayPushProgress())
            return { chunk in
                if let fraction = parser.withLock({ $0.feed(chunk) }) { progress(.toServer(fraction)) }
            }
        }
    }

    /// See `GitClient.fetch(in:userInitiated:)` for BatchMode. The unattended ones also keep credential
    /// helpers from opening a window.
    private static func sshEnvironment(isAttended: Bool, _ store: GitRelayStore) async -> [String: String] {
        let configured = try? await store.git(["config", "--get", "core.sshCommand"])
        let inherited = ProcessInfo.processInfo.environment.merging(store.environment) { $1 }
        let ssh = GitClient.sshEnvironment(
            batchMode: !isAttended, inherited: inherited, configuredCommand: configured?.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard !isAttended else { return ssh }
        return ssh.merging(["GIT_ASKPASS": "", "SSH_ASKPASS_REQUIRE": "never", "GCM_INTERACTIVE": "never"]) { $1 }
    }

    // MARK: To the machine

    private struct Delivery {
        var remote: GitRelayName
        var updates: [GitRelayName: String]
        var deletions: [GitRelayName] = []
        var tags: [GitRelayStore.Tag] = []

        var isEmpty: Bool { updates.isEmpty && deletions.isEmpty && tags.isEmpty }

        /// Read by `deliveryScript`: the kind, then a line for `git update-ref --stdin`.
        ///
        /// The refs are named here and not taken from the bundle, which leaves out every ref whose
        /// commit the other side has already.
        var lines: String {
            let prefix = "refs/remotes/\(remote.text)/"
            return (deletions.map { "1 delete \(prefix)\($0.text)\n" } + updates.map { "2 update \(prefix)\($0.key.text) \($0.value)\n" }
                + tags.map { "3 create refs/tags/\($0.name.text) \($0.object)\n" }).joined()
        }
    }

    /// Hands over the objects the machine lacks, then moves its remote-tracking refs.
    private func deliver(
        _ delivery: Delivery, from address: GitRelayAddress, in store: GitRelayStore, to place: RemotePath, _ survey: GitRelaySurvey, wantsStatus: Bool,
        progress: (@Sendable (GitRelayProgress) -> Void)?
    ) async throws -> GitStatus? {
        let bundle = try await bundle(delivery, from: address, in: store, for: survey)
        defer { if let bundle { try? FileManager.default.removeItem(at: bundle) } }
        let list = Data(delivery.lines.utf8)
        let size = try bundle.map { try FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int ?? 0 } ?? 0
        let name = UUID().uuidString.lowercased()
        progress?(.toMachine(size == 0 ? nil : 0))

        var stdin = list
        var source = bundle == nil ? "none" : "inline"
        if let bundle, size > limits.piece {
            source = "sent"
            do {
                try await send(bundle, size: size, as: name, to: place, progress: progress)
            } catch {
                // Not in this task, which may be the cancelled one. If the machine is gone the file
                // stays, and a later delivery removes it.
                Task.detached { try? await Self.removeSent(name, in: place) }
                throw error
            }
        } else if let bundle {
            stdin += try Data(contentsOf: bundle)
        }

        // In a task of its own, because being cancelled must not stop git while it moves refs.
        let arguments = [String(list.count), name, source, wantsStatus ? "status" : ""]
        let output = try await Task { [stdin] in
            try await GitRelayMachine.run(Self.deliveryScript, arguments, in: place, stdin: stdin, waitsForPATH: true, timeout: nil)
        }.value
        guard output.status == 0 else {
            let error = GitError(command: "git fetch", output: GitRelayMachine.readable(output))
            throw GitError(message: String(localized: "The commits from \(address.host) are on this Mac, but the machine couldn't take them: \(error.message)"))
        }
        progress?(.toMachine(1))
        guard wantsStatus else { return nil }
        return GitParser.status(String(decoding: output.stdout, as: UTF8.self).split(separator: "\n").joined(separator: "\0"))
    }

    /// Nil when the machine has all the objects.
    private func bundle(_ delivery: Delivery, from address: GitRelayAddress, in store: GitRelayStore, for survey: GitRelaySurvey) async throws -> URL? {
        guard !delivery.updates.isEmpty || !delivery.tags.isEmpty else { return nil }
        let known = try await store.commits(among: Array(Set(survey.tracking.values).union(survey.head.map { [$0] } ?? [])).sorted())
        let prefix = GitRelayStore.serverBranches(address)
        let wanted = (delivery.updates.keys.map { prefix + $0.text } + delivery.tags.map { "refs/tags/" + $0.name.text }).sorted()
        let input = (wanted + known.map { "^" + $0 }).map { $0 + "\n" }.joined()

        var environment: [String: String] = [:]
        var shallowFile: URL?
        defer { if let shallowFile { try? FileManager.default.removeItem(at: shallowFile) } }
        if !survey.shallow.isEmpty {
            // Ends the history here where it ends there. Otherwise git takes everything older than
            // what the machine has for something it has too.
            let file = try store.temporaryFile()
            try Data(survey.shallow.map { $0 + "\n" }.joined().utf8).write(to: file)
            environment["GIT_SHALLOW_FILE"] = file.path(percentEncoded: false)
            shallowFile = file
        }
        // Git refuses to make an empty bundle.
        let news = try await store.git(["rev-list", "--max-count=1", "--stdin"], input: input, environment: environment)
        try store.checked(news, "git rev-list")
        guard !news.stdout.isEmpty || delivery.tags.contains(where: \.isAnnotated) else { return nil }

        let file = try store.temporaryFile()
        do {
            // No window means no delta against something the machine has: a partial clone may know
            // of a file without having it. It costs size, so only then.
            let window = survey.isPartial ? ["-c", "pack.window=0"] : []
            let output = try await store.git(window + ["bundle", "create", "--quiet", file.path(percentEncoded: false), "--stdin"], input: input, environment: environment)
            try store.checked(output, "git bundle")
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        return file
    }

    private func send(_ file: URL, size: Int, as name: String, to place: RemotePath, progress: (@Sendable (GitRelayProgress) -> Void)?) async throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var sent = 0
        while let piece = try handle.read(upToCount: limits.piece), !piece.isEmpty {
            let output = try await GitRelayMachine.run(Self.pieceScript, [name], in: place, stdin: piece, waitsForPATH: false, timeout: nil)
            guard output.status == 0 else {
                throw GitError(command: "git fetch", output: GitRelayMachine.readable(output))
            }
            sent += piece.count
            guard Int(String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) == sent else { throw RemoteCommandError.unexpectedAnswer }
            progress?(.toMachine(Double(sent) / Double(size)))
        }
    }

    private static func removeSent(_ name: String, in place: RemotePath) async throws {
        _ = try await GitRelayMachine.run(Self.findFolder + #"rm -f "$dir/archipel-incoming-$1""#, [name], in: place, waitsForPATH: false, timeout: .seconds(20))
    }

    private static let findFolder = #"""
        command -v git >/dev/null 2>&1 || exit 127
        unset CDPATH
        dir=$(git rev-parse --git-common-dir) && dir=$(cd -- "$dir" && pwd -P) || exit 1

        """#

    private static let pieceScript = findFolder + #"""
        umask 077
        cat >>"$dir/archipel-incoming-$1" && wc -c <"$dir/archipel-incoming-$1"
        """#

    /// Reads the list of refs, whose length is `$1`, and with `inline` the bundle after it.
    ///
    /// - Branches that are gone go first and by themselves: `a` has to be gone before there can be `a/b`.
    /// - A tag that is there already stays as it is, as with a fetch. One that can't be made is no
    ///   reason to fail.
    /// - `find` removes what a lost connection left behind, but nothing another Mac may be sending now.
    private static let deliveryScript = findFolder + #"""
        in=$dir/archipel-incoming-$2
        trap 'rm -f "$in" "$in".*' EXIT
        trap 'exit 1' HUP INT TERM
        umask 077
        find "$dir" ! -path "$dir" -prune -type f -name 'archipel-incoming-*' -mtime +0 -exec rm -f {} + 2>/dev/null
        cat >"$in.all" || exit 1
        head -c "$1" "$in.all" >"$in.list" || exit 1
        case $3 in
        inline) tail -c +"$(($1 + 1))" "$in.all" >"$in" && rm -f "$in.all" && git bundle unbundle "$in" >/dev/null || exit 1 ;;
        sent) git bundle unbundle "$in" >/dev/null || exit 1 ;;
        esac
        sed -n 's/^1 //p' "$in.list" | git update-ref --no-deref --stdin || exit 1
        sed -n 's/^2 //p' "$in.list" | git update-ref --no-deref --stdin || exit 1
        sed -n 's/^3 //p' "$in.list" >"$in.tags"
        if [ -s "$in.tags" ]; then
          { git for-each-ref --format='have %(refname)' refs/tags; cat "$in.tags"; } |
            awk '$1 == "have" { have[$2]; next } !($2 in have)' | git update-ref --no-deref --stdin >/dev/null 2>&1
        fi
        if [ "$4" = status ]; then git status --porcelain=v2 --branch --untracked-files=no | grep '^# '; fi
        exit 0
        """#

    // MARK: From the machine

    /// Commits of the machine that are most likely here too. They only save sending: the machine
    /// ignores what it doesn't know. All go into one command line there, hence the limit.
    private static func likelyBases(_ survey: GitRelaySurvey, _ plan: GitRelaySurvey.PushPlan) -> [String] {
        let tracking = survey.trackingBranches(of: plan.remote)
        let first = [plan.destination, survey.defaultBranches[plan.remote]].compactMap { $0.flatMap { tracking[$0] } }
        var seen = Set<String>()
        return Array((first + tracking.values.sorted() + survey.tracking.values.sorted()).filter { seen.insert($0).inserted }.prefix(400))
    }

    /// Runs the pre-push hook, then takes over `commit` and what it needs.
    private func take(
        _ commit: String, of branch: GitRelayName, for plan: GitRelaySurvey.PushPlan, known: [String], sends: Bool, from place: RemotePath, _ survey: GitRelaySurvey,
        into store: GitRelayStore, tracked: String?, progress: (@Sendable (GitRelayProgress) -> Void)?
    ) async throws {
        let file = try store.temporaryFile()
        defer { try? FileManager.default.removeItem(at: file) }
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        let nothing = String(repeating: "0", count: commit.utf8.count)
        // As git tells a hook what is about to be pushed. Nothing at all when the server has it.
        let hookLine = tracked == commit ? "" : "refs/heads/\(branch.text) \(commit) refs/heads/\(plan.destination.text) \(tracked ?? nothing)\n"
        let received = Mutex(0)
        progress?(.fromMachine(bytes: 0))
        let output: RemoteCommandOutput
        do {
            output = try await GitRelayMachine.run(
                Self.takeScript, [commit, survey.hasPushHook ? "hook" : "", plan.remote.text, hookLine, sends ? "send" : ""] + known,
                in: place, waitsForPATH: survey.hasPushHook, timeout: nil, outputLimit: limits.incoming
            ) { piece in
                try handle.write(contentsOf: piece)
                let count = received.withLock { count in
                    count += piece.count
                    return count
                }
                progress?(.fromMachine(bytes: count))
            }
        } catch RemoteCommandError.outputTooLarge {
            throw GitRelayError.tooLarge(limit: limits.incoming)
        }
        guard output.status == 0 else {
            let readable = GitRelayMachine.readable(output)
            if output.status == 93, readable.stderr.isEmpty { throw GitError(message: String(localized: "The repository's pre-push hook stopped the push.")) }
            throw GitError(command: "git push", output: readable)
        }
        guard sends else { return }
        try GitRelayBundle.check(file, holds: commit, as: Self.sentRef)
        try await takeIn(file, into: store)
        guard try await store.git(["rev-parse", "--verify", "--quiet", GitRelayStore.taken + "^{commit}"]).stdout.trimmingCharacters(in: .newlines) == commit else {
            throw RemoteCommandError.unexpectedAnswer
        }
    }

    private func takeIn(_ bundle: URL, into store: GitRelayStore) async throws {
        let output = try await store.git(
            ["fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--", bundle.path(percentEncoded: false), "+\(Self.sentRef):\(GitRelayStore.taken)"],
            // A few bytes can stand for an object of any size, which git would make room for.
            environment: ["GIT_ALLOW_PROTOCOL": "file", "GIT_ALLOC_LIMIT": "1g"], lane: .network
        )
        guard output.status == 0 else {
            store.removeLeftovers()
            throw GitRelayError.unusableCommits(GitError(command: "git fetch", output: output).message)
        }
    }

    private static let sentRef = "refs/archipel/push"

    /// `$1` the commit, `$2` to run the hook, `$3` the remote, `$4` what the hook reads, `$5` to send,
    /// then the commits this Mac has.
    ///
    /// A bundle can only hold what a ref points to, and the branch may move while the hook runs.
    private static let takeScript = #"""
        command -v git >/dev/null 2>&1 || exit 127
        unset CDPATH
        commit=$1 hook=$2 remote=$3 line=$4 send=$5
        shift 5
        if [ -n "$hook" ]; then
          (
            top=$(git rev-parse --show-toplevel) && [ -n "$top" ] && cd -- "$top"
            path=$(git rev-parse --git-path hooks/pre-push)
            case $path in /*) ;; *) path=./$path ;; esac
            printf '%s' "$line" | "$path" "$remote" "$(git remote get-url --push "$remote")" >&2
          ) || exit 93
        fi
        [ -n "$send" ] || exit 0
        git update-ref refs/archipel/push "$commit" || exit 1
        trap 'git update-ref -d refs/archipel/push' EXIT
        trap 'exit 1' HUP INT TERM PIPE
        git bundle create - refs/archipel/push --ignore-missing --not "$@"
        """#

    /// What `git push` would have noted down over there.
    private func recordPush(of commit: String, _ branch: GitRelayName, _ plan: GitRelaySurvey.PushPlan, updatesTracking: Bool, in place: RemotePath) async throws {
        let arguments = [plan.remote.text, plan.destination.text, commit, branch.text, updatesTracking ? "track" : "", plan.setsUpstream ? "upstream" : ""]
        do {
            let output = try await Task {
                try await GitRelayMachine.run(Self.recordScript, arguments, in: place, waitsForPATH: false, timeout: GitRelaySurvey.timeout)
            }.value
            guard output.status == 0 else { throw GitError(command: "git", output: GitRelayMachine.readable(output)) }
        } catch {
            throw GitRelayError.pushedButNotRecorded(error.localizedDescription)
        }
    }

    private static let recordScript = #"""
        command -v git >/dev/null 2>&1 || exit 127
        if [ -n "$5" ]; then git update-ref --no-deref "refs/remotes/$1/$2" "$3" || exit 1; fi
        if [ -n "$6" ]; then git config --replace-all "branch.$4.remote" "$1" && git config --replace-all "branch.$4.merge" "refs/heads/$2" || exit 1; fi
        """#

    // MARK: Small things

    /// The same words as `GitClient.pull`.
    private static func goneUpstreamMessage(_ upstream: String) -> String {
        String(localized: "\(upstream) no longer exists, so there is nothing to pull. Publish the branch to push it again.")
    }

    /// Returns at the deadline even while something that must not be stopped runs on.
    private static func limited(to timeout: Duration?, orThrow error: GitError, _ work: @escaping @Sendable () async throws -> Void) async throws {
        guard let timeout else { return try await work() }
        let (outcomes, outcome) = AsyncStream.makeStream(of: Result<Void, any Error>.self)
        let task = Task {
            do {
                try await work()
                outcome.yield(.success(()))
            } catch {
                outcome.yield(.failure(error))
            }
        }
        let timer = Task {
            try await Task.sleep(for: timeout, clock: .suspending)
            outcome.yield(.failure(error))
        }
        defer {
            task.cancel()
            timer.cancel()
        }
        for await first in outcomes { return try first.get() }
        throw CancellationError()
    }
}

/// Where an operation is. A fraction is nil until it is known.
public enum GitRelayProgress: Equatable, Sendable {
    case fromServer(Double?)
    case toMachine(Double?)
    /// How much there will be is not known in advance.
    case fromMachine(bytes: Int)
    case toServer(Double?)
    /// The last line git or one of its hooks wrote. Only for a repository on this Mac.
    case output(String)
}

public enum GitRelayError: Error, Equatable, Sendable, LocalizedError {
    /// The app asks the owner about the approval's address and passes it to `GitRelay.approve`.
    case addressNotApproved(GitRelayApproval)
    case addressRefused(remote: String, GitRelayAddress.Refusal)
    /// Only for a fetch nobody asked for. The first one has to be the user's.
    case neverFetched
    case tooLarge(limit: Int)
    /// The server names another address, which nobody approved.
    case moved(GitRelayAddress)
    /// Git found something wrong with what the machine sent.
    case unusableCommits(String)
    case pushedButNotRecorded(String)
    /// None of the approved addresses is a repository on GitHub.
    case notOnGitHub

    public var errorDescription: String? {
        switch self {
        case let .addressNotApproved(approval):
            String(localized: "\(approval.remote) is at \(approval.address.description). Archipel needs your approval before it signs in there.")
        case let .addressRefused(remote, refusal):
            String(localized: "Archipel can't connect to \(remote). \(refusal.localizedDescription)")
        case .neverFetched: String(localized: "Nothing has been fetched for this repository yet.")
        case let .tooLarge(limit):
            String(localized: "This is more than \(Int64(limit).formatted(.byteCount(style: .file))), which is the most Archipel passes on for a repository on another machine.")
        case let .moved(address):
            String(localized: "The server says that \(address.description) has moved. Archipel only goes to the address you approved, so change the remote's address on the machine to the new one.")
        case let .unusableCommits(reason): String(localized: "Archipel didn't take the commits from the machine because something is wrong with them: \(reason)")
        case let .pushedButNotRecorded(reason): String(localized: "The branch was pushed, but the machine couldn't be told: \(reason) Fetch to bring it up to date.")
        case .notOnGitHub: String(localized: "This repository isn't on GitHub, or its address there hasn't been approved yet.")
        }
    }
}
