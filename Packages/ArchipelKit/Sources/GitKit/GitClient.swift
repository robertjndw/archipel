import Foundation
import RemoteFolderKit
import Synchronization

public struct GitClient: Sendable {
    /// Where a discarded file goes that no commit holds. The system Trash unless a caller says
    /// otherwise, which is what lets tests discard without filling the Trash of whoever runs them.
    let moveToTrash: @Sendable (URL) throws -> Void

    public init() {
        moveToTrash = { try GitProcess.moveToTrash($0) }
    }

    public init(moveToTrash: @escaping @Sendable (URL) throws -> Void) {
        self.moveToTrash = moveToTrash
    }

    /// Makes every client of this process that was not given a trash of its own put discarded
    /// files into `folder`. The system Trash belongs to the user account, whatever HOME says, so
    /// the UI test build, which really discards files, would otherwise leave them in the Trash of
    /// whoever runs the tests.
    public static func discardInto(_ folder: URL) {
        GitProcess.trashFolder.withLock { $0 = folder }
    }

    /// Gives every git this process starts the user's own PATH, once `resolve` has it. An app
    /// started from the Dock has launchd's bare PATH, where the tools git itself runs are missing
    /// when they come from Homebrew: hook managers (husky, lefthook), git-lfs, gpg, credential helpers.
    ///
    /// Asking a login shell takes a while. Commands that only read never wait for the answer and
    /// run with the inherited PATH until it is there, so status polling starts at once. Commands
    /// that write wait, because those are the ones that run hooks and filters.
    public static func resolveSearchPATH(_ resolve: @escaping @Sendable () async -> String) {
        GitProcess.searchPATH.resolve(resolve)
    }

    public func isRepository(_ folder: URL) async -> Bool {
        (try? await checkIsRepository(folder)) ?? false
    }

    /// Like `isRepository`, but throws when there was no answer: the machine the folder is on isn't
    /// connected or has no git, or git refuses the repository, as it does one of another user.
    /// Whoever forgets something about a folder that is no repository needs to know the difference.
    public func checkIsRepository(_ folder: URL) async throws -> Bool {
        try await repositoryKind(of: folder) == .checkedOut
    }

    public enum RepositoryKind: Sendable {
        case none
        /// No files of its own, but it can have worktrees. Also a folder whose `.git` file points to a
        /// bare repository next to the worktrees.
        case bare
        case checkedOut
    }

    /// Throws like `checkIsRepository`.
    public func repositoryKind(of folder: URL) async throws -> RepositoryKind {
        do {
            // The message is looked at below, so it has to be in English.
            let environment = folder.isRemote ? [:] : ["LC_ALL": "C"]
            let result = try await GitProcess.run(["rev-parse", "--is-inside-work-tree"], in: folder, readOnly: true, environment: environment, reach: .anyMachine)
            if result.status == 0 { return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true" ? .checkedOut : .bare }
            if result.stderr.contains("not a git repository") { return .none }
            throw GitError(command: "git rev-parse", output: result)
        } catch is GitError where !folder.isRemote && !FileManager.default.fileExists(atPath: folder.path) {
            return .none
        } catch RemoteCommandError.folderNotFound {
            return .none
        }
    }

    /// Makes `folder` a repository, unless it is one. Nothing in it is added or committed.
    public func createRepository(in folder: URL) async throws {
        // `git init` on a bare repository makes it one with files.
        guard try await repositoryKind(of: folder) == .none else { return }
        // Without a name of the user's own, git still starts on `master`. As a setting and not with
        // `-b`, which an old git on another machine would refuse.
        let configured = try await run(["config", "--get", "init.defaultBranch"], in: folder, acceptedExitCodes: [0, 1], reach: .anyMachine)
        let branch = configured.allSatisfy(\.isWhitespace) ? ["-c", "init.defaultBranch=main"] : []
        _ = try await run(branch + ["init", "-q"], in: folder, readOnly: false, reach: .anyMachine)
    }

    public func currentBranch(in folder: URL) async -> String? {
        // symbolic-ref also answers on an unborn branch, unlike rev-parse --abbrev-ref. The full name
        // with its prefix cut off, because `--short` turns `v2` into `heads/v2` when a tag is called
        // `v2` too, and that is no branch name to switch to or compare with.
        (try? await checkedOutBranch(in: folder)) ?? nil
    }

    /// `currentBranch` for a caller that has to tell a detached HEAD from a machine that didn't answer.
    public func checkedOutBranch(in folder: URL) async throws -> String? {
        let prefix = "refs/heads/"
        let ref = try await run(["symbolic-ref", "-q", "HEAD"], in: folder, acceptedExitCodes: [0, 1], reach: .anyMachine).trimmingCharacters(in: .whitespacesAndNewlines)
        return ref.hasPrefix(prefix) && ref.count > prefix.count ? String(ref.dropFirst(prefix.count)) : nil
    }

    /// The git directory shared by the main checkout and all its linked worktrees, which is where
    /// refs and the list of worktrees live. Nil for a folder outside any repository.
    public func commonDirectory(of folder: URL) async -> URL? {
        guard let output = try? await run(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: folder, reach: .anyMachine) else { return nil }
        var path = output.trimmingCharacters(in: .newlines)
        if folder.isRemote { path = Self.absolutePath(answer: path, askedIn: folder) }
        return path.isEmpty ? nil : RemotePath.folder(at: path, sameMachineAs: folder)
    }

    /// git before 2.31, which machines still have, repeats `--path-format=absolute` as its first line
    /// and answers relative to the folder.
    private static func absolutePath(answer: String, askedIn folder: URL) -> String {
        let option = "--path-format=absolute\n"
        guard answer.hasPrefix(option), let base = RemotePath(folder) else { return answer }
        let path = String(answer.dropFirst(option.count))
        guard !path.hasPrefix("/") else { return path }
        var names = base.absolutePath.split(separator: "/")
        for name in path.split(separator: "/") where name != "." {
            if name == ".." { _ = names.popLast() } else { names.append(name) }
        }
        return "/" + names.joined(separator: "/")
    }

    /// Whether both refs exist and point at the same commit. Full ref names (`refs/heads/x`), so a
    /// branch named like an option or a tag of the same name cannot get in the way.
    public func refsMatch(_ first: String, _ second: String, in folder: URL) async -> Bool {
        // The trailing `--` makes a missing ref an error instead of something to look for as a file.
        guard let output = try? await run(["rev-parse", first + "^{commit}", second + "^{commit}", "--"], in: folder, reach: .anyMachine) else { return false }
        let lines = output.split(whereSeparator: \.isNewline)
        return lines.count >= 2 && lines[0] == lines[1]
    }

    /// The commits without parents that HEAD's history starts from, sorted. Every clone of a
    /// repository has the same ones, and an unrelated repository has none of them, so they identify
    /// a repository after its folder is gone. Nil outside a repository or before its first commit.
    public func rootCommits(in folder: URL) async -> [String]? {
        guard let output = try? await run(["rev-list", "--max-parents=0", "HEAD", "--"], in: folder, reach: .anyMachine) else { return nil }
        let roots = output.split(whereSeparator: \.isNewline).map(String.init).sorted()
        return roots.isEmpty ? nil : roots
    }

    public func worktrees(of repository: URL) async throws -> [GitWorktreeEntry] {
        let arguments = ["worktree", "list", "--porcelain"]
        do {
            return GitParser.worktrees(try await run(arguments + ["-z"], in: repository, reach: .anyMachine), of: repository)
        } catch let error as GitError where repository.isRemote {
            // git before 2.36, as in Ubuntu 22.04, does not know `-z`. A line break in a path then
            // cuts it short, which names no worktree.
            guard let output = try? await run(arguments, in: repository, reach: .anyMachine) else { throw error }
            return GitParser.worktrees(output, of: repository, separator: "\n")
        }
    }

    /// `lstrip=2` rather than `short` here and below: `short` disambiguates against every kind of
    /// ref, so a branch named like a tag would come back as `heads/v2`, and `origin/x` as
    /// `remotes/origin/x` beside a local branch named `origin/x`.
    public func localBranches(in repository: URL) async throws -> [String] {
        try await run(["for-each-ref", "--format=%(refname:lstrip=2)", "refs/heads/"], in: repository, reach: .anyMachine)
            .split(separator: "\n")
            .map(String.init)
    }

    /// Remote-tracking branches as `origin/name`. The symbolic `origin/HEAD` is left out: it only
    /// points at one of the others, and switching to it would leave HEAD detached.
    public func remoteBranches(in repository: URL) async throws -> [String] {
        try await run(["for-each-ref", "--format=%(refname:lstrip=2)%09%(symref)", "refs/remotes/"], in: repository, reach: .anyMachine)
            .split(separator: "\n")
            .compactMap { line in
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                guard fields.count == 2, fields[1].isEmpty else { return nil }
                return String(fields[0])
            }
    }

    /// Checks out another branch in place. Uncommitted changes come along if they don't conflict,
    /// otherwise git refuses and nothing changes. `switch` instead of `checkout` because it never
    /// overwrites files or detaches HEAD by accident.
    public func switchBranch(to target: GitSwitchTarget, in folder: URL) async throws {
        let args = switch target {
        // --no-guess so a typo never quietly creates a tracking branch from a remote of that name.
        // The `--` keeps a ref that starts with a dash from being read as an option.
        case .local(let branch): ["switch", "--no-guess", "--", branch]
        case .remote(let remoteBranch): ["switch", "--track", "--", remoteBranch]
        // --no-track for the same reason as in addWorktree: a remote base must not become the upstream.
        case .new(let branch, let base): ["switch", "-c", branch] + (base.map { ["--no-track", "--", $0] } ?? [])
        }
        let before = await currentBranch(in: folder)
        let result = try await GitProcess.run(args, in: folder, readOnly: false, reach: .anyMachine)
        guard result.status != 0 else { return }
        // A failing post-checkout hook makes git exit with its code after the switch is done. The
        // branch was then switched all the same, and an error would leave the app believing
        // otherwise. Already being on the branch proves nothing, so that case keeps the error.
        if let expected = await switchedBranchName(for: target, in: folder), expected != before,
           await currentBranch(in: folder) == expected {
            return
        }
        throw GitError(switchFailure: result)
    }

    /// The local branch `switchBranch` ends up on for `target`.
    private func switchedBranchName(for target: GitSwitchTarget, in folder: URL) async -> String? {
        switch target {
        case .local(let branch), .new(let branch, _): return branch
        case .remote(let remoteBranch):
            // `--track` names the new branch after the part behind the remote, and remote names may contain slashes.
            let remote = await remoteNames(in: folder).filter { remoteBranch.hasPrefix($0 + "/") }.max { $0.count < $1.count }
            return remote.map { String(remoteBranch.dropFirst($0.count + 1)) }
        }
    }

    /// `base` is the ref a new branch starts from; nil means HEAD. It is ignored for an existing branch.
    public func addWorktree(repository: URL, path: URL, branch: String, createBranch: Bool, base: String? = nil) async throws {
        // --no-track because branching off `origin/main` would otherwise make it the upstream: status
        // then reads "ahead of origin/main" and a plain push is refused for the mismatched name.
        let folder = try Self.argument(path, for: repository)
        let args = createBranch
            ? ["worktree", "add", "-b", branch] + (base == nil ? [] : ["--no-track"]) + ["--", folder] + (base.map { [$0] } ?? [])
            : ["worktree", "add", "--", folder, branch]
        try await addWorktree(args, repository: repository, path: path, branch: branch, createsBranch: createBranch)
    }

    /// A worktree on a new local branch that starts at and tracks `remoteBranch` (`origin/feature`),
    /// for a branch that so far only exists on the remote. Unlike a new branch off a base, the
    /// remote branch is meant to be the upstream here. Fails when `branch` already exists locally.
    public func addWorktree(repository: URL, path: URL, branch: String, tracking remoteBranch: String) async throws {
        let args = ["worktree", "add", "--track", "-b", branch, "--", try Self.argument(path, for: repository), remoteBranch]
        try await addWorktree(args, repository: repository, path: path, branch: branch, createsBranch: true)
    }

    /// `path` for a git that runs where `repository` is. A folder of this Mac would otherwise be
    /// made or removed at the same place on the other machine.
    private static func argument(_ path: URL, for repository: URL) throws(RemoteFolderError) -> String {
        guard RemotePath.areOnSameMachine(path, repository) else { throw RemoteFolderError() }
        return path.path
    }

    /// git's exit code alone does not say whether the worktree is there. A failing post-checkout
    /// hook fails the command after the worktree is complete and registered, and the caller would
    /// then never list it while a retry fails because it exists. With `-b`, a checkout that fails
    /// (a smudge filter, say) removes the folder again but keeps the new branch, which a retry
    /// with the same name then runs into.
    private func addWorktree(_ args: [String], repository: URL, path: URL, branch: String, createsBranch: Bool) async throws {
        let branchRef = "refs/heads/\(branch)"
        let branchExisted = createsBranch ? await refExists(branchRef, in: repository, reach: .anyMachine) : true
        let result = try await GitProcess.run(args, in: repository, readOnly: false, reach: .anyMachine)
        guard result.status != 0 else { return }
        let entries = (try? await worktrees(of: repository)) ?? []
        if let entry = await entry(at: path, in: entries) {
            // The hook's complaint has nowhere to go in this API, and the worktree is usable as it is.
            if entry.branch == branch, !entry.isPrunable { return }
        } else if !branchExisted, !entries.contains(where: { $0.branch == branch }), await refExists(branchRef, in: repository, reach: .anyMachine) {
            // Only a branch this call created, which nothing can have built on yet. `-D` because a
            // base other than HEAD makes it look unmerged; git still refuses it while checked out.
            _ = try? await GitProcess.run(["branch", "-D", "--", branch], in: repository, readOnly: false, reach: .anyMachine)
        }
        throw GitError(worktreeAddFailure: result)
    }

    private func entry(at path: URL, in entries: [GitWorktreeEntry]) async -> GitWorktreeEntry? {
        guard path.isRemote else {
            let target = Self.canonicalPath(path)
            return entries.first { Self.canonicalPath($0.path) == target }
        }
        // Only the machine can resolve its symlinks. What git lists already is resolved.
        let top = try? await run(["rev-parse", "--show-toplevel"], in: path, reach: .anyMachine).trimmingCharacters(in: .newlines)
        let target = RemotePath(top.flatMap { RemotePath.folder(at: $0, sameMachineAs: path) } ?? path)?.absolutePath
        return entries.first { RemotePath($0.path)?.absolutePath == target }
    }

    /// git lists worktrees with symlinks resolved (`/private/var` for `/var`), so a path from
    /// elsewhere is resolved the same way before comparing. A folder that is gone stays as it is.
    private static func canonicalPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The remote's default branch as `origin/main`, read from the local `origin/HEAD`. Clones set
    /// that, but `git remote add` does not, so `origin/main` and `origin/master` are tried after it.
    /// Nil without such a branch, which includes having no origin at all. Never touches the network.
    public func remoteDefaultBranch(in repository: URL) async -> String? {
        // Not `--short`, for the same reason as in `currentBranch`.
        let prefix = "refs/remotes/"
        if let output = try? await run(["symbolic-ref", "-q", "refs/remotes/origin/HEAD"], in: repository, reach: .anyMachine) {
            let ref = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if ref.hasPrefix(prefix), ref.count > prefix.count { return String(ref.dropFirst(prefix.count)) }
        }
        for name in ["main", "master"] {
            if await refExists("refs/remotes/origin/\(name)", in: repository, reach: .anyMachine) { return "origin/\(name)" }
        }
        return nil
    }

    /// Splits a remote-tracking branch such as `origin/feature/x` into remote and branch, or nil when
    /// `ref` is not one. A local branch of the same name wins, as it does when git resolves the name.
    public func remoteTrackingBranch(_ ref: String, in repository: URL) async -> (remote: String, branch: String)? {
        guard await !refExists("refs/heads/\(ref)", in: repository, reach: .anyMachine),
              await refExists("refs/remotes/\(ref)", in: repository, reach: .anyMachine),
              let output = try? await run(["remote"], in: repository, reach: .anyMachine)
        else { return nil }
        // Remote names may contain slashes themselves, so match against the configured names.
        let remote = output.split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { ref.hasPrefix($0 + "/") }
            .max { $0.count < $1.count }
        guard let remote else { return nil }
        return (remote, String(ref.dropFirst(remote.count + 1)))
    }

    /// Updates a single remote-tracking branch, e.g. right before branching off it. The sheet waits
    /// on this, so a dead connection should fail fast.
    ///
    /// The stall limits below only cover a transfer that has started. `timeout` bounds the whole
    /// call, including a connection that never answers and the wait for a slot behind other
    /// fetches that hang on the same dead network.
    public func fetch(branch: String, from remote: String, in repository: URL, timeout: Duration) async throws {
        if repository.isRemote {
            return try await Self.relayed(isAttended: false) { try await $0.fetch(branch: branch, from: remote, in: repository, timeout: timeout) }
        }
        let (outcomes, outcome) = AsyncStream.makeStream(of: Result<Void, any Error>.self)
        let work = Task {
            do {
                try await fetch(branch: branch, from: remote, in: repository)
                outcome.yield(.success(()))
            } catch {
                outcome.yield(.failure(error))
            }
        }
        let timer = Task {
            try await Task.sleep(for: timeout)
            outcome.yield(.failure(GitError(message: String(localized: "Fetching \(branch) from \(remote) took too long."))))
        }
        // Cancelling stops the git process, or keeps it from starting once its slot comes up.
        defer {
            work.cancel()
            timer.cancel()
        }
        // Ends without an outcome when the caller is cancelled.
        for await first in outcomes { return try first.get() }
        throw CancellationError()
    }

    public func fetch(branch: String, from remote: String, in repository: URL) async throws {
        if repository.isRemote { return try await Self.relayed(isAttended: false) { try await $0.fetch(branch: branch, from: remote, in: repository) } }
        let args = [
            "-c", "http.lowSpeedLimit=1000", "-c", "http.lowSpeedTime=15",
            "fetch", "--quiet", "--no-tags", "--", remote, "refs/heads/\(branch)",
        ]
        let environment = await sshEnvironment(batchMode: true, in: repository)
        let result = try await GitProcess.retryingLostRefRace {
            try await GitProcess.run(args, in: repository, readOnly: false, environment: environment, lane: .network)
        }
        guard result.status == 0 else { throw GitError(command: "git fetch", output: result) }
    }

    private func refExists(_ ref: String, in repository: URL, reach: GitProcess.Reach = .thisMac) async -> Bool {
        let result = try? await GitProcess.run(["rev-parse", "--verify", "-q", ref], in: repository, readOnly: true, reach: reach)
        return result?.status == 0
    }

    /// Asks git rather than reimplementing check-ref-format's rules. Uses `--branch`, so it also
    /// rejects names git would refuse for a branch specifically, such as `-x` or `HEAD`.
    public func isValidBranchName(_ name: String, in repository: URL) async -> Bool {
        let result = try? await GitProcess.run(["check-ref-format", "--branch", name], in: repository, readOnly: true, reach: .anyMachine)
        return result?.status == 0
    }

    /// Whether `branch` would collide with one of `existing`. Refs are paths, so `a/b` cannot exist
    /// beside `a`, nor `a` beside `a/b`, and git refuses either with a message about a lock file.
    public static func branchNameConflicts(_ branch: String, with existing: Set<String>) -> Bool {
        if existing.contains(branch) { return true }
        var prefix = Substring(branch)
        while let slash = prefix.lastIndex(of: "/") {
            prefix = prefix[..<slash]
            if existing.contains(String(prefix)) { return true }
        }
        return existing.contains { $0.hasPrefix(branch + "/") }
    }

    /// `base`, then `base-2` up to `base-100`, for finding a free branch name. Lazy because the
    /// first one is usually free.
    public static func numberedBranchNames(_ base: String) -> LazyMapSequence<ClosedRange<Int>, String> {
        (1...100).lazy.map { $0 == 1 ? base : "\(base)-\($0)" }
    }

    /// `suggested`, numbered if it has to be, so that the branch `name` makes of it is free. Nil when
    /// no number helps, as below a branch called like its prefix.
    public static func freeBranchName(_ suggested: String, existing: Set<String>, name: (String) -> String?) -> String? {
        numberedBranchNames(suggested).first { candidate in
            name(candidate).map { !branchNameConflicts($0, with: existing) } ?? false
        }
    }

    /// Without `force` git refuses a worktree with uncommitted or untracked changes. Locked worktrees
    /// stay protected either way: git wants `--force` twice for those, and we never send that.
    public func removeWorktree(repository: URL, path: URL, force: Bool = false) async throws {
        let args = ["worktree", "remove"] + (force ? ["--force"] : []) + ["--", try Self.argument(path, for: repository)]
        try await run(args, in: repository, readOnly: false, reach: .anyMachine)
    }

    /// Reconnects worktrees that were moved by hand. Run in a moved linked worktree, it updates the
    /// repository's record of where it is; run in a moved main checkout with the linked worktrees'
    /// folders, it points those back at the repository.
    public func repairWorktrees(in folder: URL, paths: [URL] = []) async throws {
        try await run(["worktree", "repair", "--"] + paths.map(\.path), in: folder, readOnly: false)
    }

    /// Safe delete with `-d`: a branch not merged into HEAD (or its upstream) is kept, not thrown away.
    /// `mergedHead` is the head commit of the branch's merged pull request, if it has one. After a
    /// squash or rebase merge git cannot see that the branch went in, and once the remote branch is
    /// deleted there is no upstream to compare with either, so `-d` alone would keep it. A branch
    /// still at that commit has nothing the pull request did not.
    public func deleteBranch(_ branch: String, in repository: URL, mergedHead: String? = nil) async throws -> GitBranchDeletion {
        // C locale so the message below is not translated.
        let result = try await GitProcess.run(["branch", "-d", "--", branch], in: repository, readOnly: false, environment: ["LC_ALL": "C"], reach: .anyMachine)
        if result.status == 0 { return .deleted }
        // git has no dedicated exit code for this, so the message is the only way to tell it apart
        // from a missing branch or one checked out elsewhere.
        guard result.stderr.contains("not fully merged") else { throw GitError(command: "git branch", output: result) }
        guard let mergedHead, !mergedHead.isEmpty,
              let tip = try? await run(["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"], in: repository, reach: .anyMachine),
              tip.trimmingCharacters(in: .whitespacesAndNewlines) == mergedHead
        else { return .keptUnmerged }
        let forced = try await GitProcess.run(["branch", "-D", "--", branch], in: repository, readOnly: false, environment: ["LC_ALL": "C"], reach: .anyMachine)
        guard forced.status == 0 else { throw GitError(command: "git branch", output: forced) }
        return .deleted
    }

    /// Plain `-m`, never `-M`: git refusing a name that is already taken is what callers rely on.
    public func renameBranch(_ branch: String, to name: String, in folder: URL) async throws {
        // C locale so the message in the error is not translated.
        let result = try await GitProcess.run(["branch", "-m", "--", branch, name], in: folder, readOnly: false, environment: ["LC_ALL": "C"], reach: .anyMachine)
        guard result.status == 0 else { throw GitError(command: "git branch", output: result) }
    }

    /// Lists untracked files one by one (`--untracked-files=all`), which is what the Changes tab
    /// needs to stage or discard them and what `GitStatus.changedFiles` counts. The poll pays for
    /// that too: a huge untracked folder is nearly always ignored, and an ignored folder costs
    /// nothing either way.
    public func status(in folder: URL) async throws -> GitStatus {
        if folder.isRemote { return try await machineSnapshot(in: folder, countsLines: false).status }
        var status = try await status(in: folder, untracked: "all", reach: .thisMac)
        if let unfinished = Self.unfinishedOperation(in: folder) {
            status.unfinishedOperation = unfinished.operation
            status.mergeMessage = unfinished.message
        }
        return status
    }

    /// The status of `status(in:)` boiled down, with the same count.
    public func summary(in folder: URL) async throws -> GitSummary {
        GitSummary(try await status(in: folder))
    }

    /// Branch and upstream for push and pull, which have no use for the files.
    private func tracking(in folder: URL) async throws -> GitStatus {
        try await status(in: folder, untracked: "no", reach: .thisMac)
    }

    private func status(in folder: URL, untracked: String, reach: GitProcess.Reach) async throws -> GitStatus {
        var status = GitParser.status(try await run(["status", "--porcelain=v2", "-z", "--branch", "--untracked-files=\(untracked)"], in: folder, reach: reach))
        if let missing = status.goneUpstream, await upstreamRemoteHasNoBranches(of: status.branch, in: folder, reach: reach) {
            status.goneUpstream = nil
            status.pendingUpstream = missing
        }
        if let branch = status.branch, let upstream = status.upstream, GitPushConfiguration.matters(upstream: upstream, branch: branch) {
            let configured = try? await run(["config", "-z", "--get-regexp", GitPushConfiguration.pattern], in: folder, reach: reach)
            status.upstreamIsBase = GitPushConfiguration(entries: (configured ?? "").split(separator: "\0")).upstreamIsOnlyTheBase(of: branch)
        }
        return status
    }

    /// Status reports a missing upstream the same way whether the branch was deleted on the remote
    /// or was never there. What tells them apart: a remote that had a branch deleted after a merge
    /// still has the one it was merged into, while the clone of an empty repository knows no
    /// branch of its remote at all until the first push.
    ///
    /// Only asked for a branch whose upstream is missing, so the usual poll stays one git call. The same
    /// goes for `GitPushConfiguration`, which only an upstream of another name needs.
    private func upstreamRemoteHasNoBranches(of branch: String?, in folder: URL, reach: GitProcess.Reach) async -> Bool {
        guard let branch, let configured = try? await run(["config", "--get", "branch.\(branch).remote"], in: folder, reach: reach) else { return false }
        let remote = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        // "." is a local branch as upstream, which has no remote to be empty.
        guard !remote.isEmpty, remote != "." else { return false }
        guard let known = try? await run(["for-each-ref", "--count=1", "--format=%(refname)", "refs/remotes/\(remote)/"], in: folder, reach: reach) else { return false }
        return known.isEmpty
    }

    /// Commits what is staged. The message travels as its own argv element, so newlines and a leading
    /// dash are safe. stderr is surfaced on failure because a hook may reject the commit.
    ///
    /// On another machine the author, the hooks and the key that signs are that machine's. Throws
    /// `GitCommitOutcomeUnknownError` when it stopped answering in between.
    ///
    /// On this Mac, cancelling stops git and the hook it is in, and throws `CancellationError` only when
    /// no commit was made. What was staged stays staged.
    public func commit(message: String, in folder: URL, progress: (@Sendable (GitRelayProgress) -> Void)? = nil) async throws {
        if folder.isRemote { return try await commitOnMachine(message: message, in: folder) }
        let before = await head(of: folder)
        let result: GitProcess.Output
        do {
            result = try await GitProcess.run(
                ["commit", "-m", message], in: folder, readOnly: false, isStoppable: true, onStderr: Self.lineReader(progress)
            )
        } catch is CancellationError {
            // Stopped during a post-commit hook, when the commit was already there.
            guard let after = await head(of: folder), after != before else { throw CancellationError() }
            return
        }
        guard result.status == 0 else { throw GitError(commitFailure: result) }
    }

    /// Nil before the first commit.
    private func head(of folder: URL) async -> String? {
        try? await run(["rev-parse", "--verify", "--quiet", "HEAD"], in: folder)
    }

    private static func lineReader(_ progress: (@Sendable (GitRelayProgress) -> Void)?) -> (@Sendable (Data) -> Void)? {
        guard let progress else { return nil }
        let last = Mutex(GitOutputLine())
        return { chunk in
            if let line = last.withLock({ $0.feed(chunk) }) { progress(.output(line)) }
        }
    }

    /// The URL of `origin`, or nil without one.
    public func originURL(in folder: URL) async -> String? {
        guard let output = try? await run(["remote", "get-url", "origin"], in: folder, reach: .anyMachine) else { return nil }
        let url = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return url.isEmpty ? nil : url
    }

    /// True when any remote is configured.
    public func hasRemote(in folder: URL) async -> Bool {
        let output = try? await run(["remote"], in: folder, reach: .anyMachine)
        return output?.contains(where: { !$0.isWhitespace }) == true
    }

    /// The configured remotes; empty without any, or when git cannot be asked.
    public func remoteNames(in folder: URL) async -> [String] {
        guard let output = try? await run(["remote"], in: folder, reach: .anyMachine) else { return [] }
        return output.split(whereSeparator: \.isNewline).map(String.init)
    }

    /// The remote `push` publishes a branch without a usable upstream to, or nil when that would
    /// be a guess. A branch whose upstream is gone goes back to the remote it was on. Otherwise
    /// `origin`, or the only remote there is, whatever it is called.
    public static func publishRemote(among remotes: [String], goneUpstream: String? = nil) -> String? {
        // Remote names may contain slashes themselves, so the longest one that fits wins.
        if let goneUpstream, let remote = remotes.filter({ goneUpstream.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }) {
            return remote
        }
        if remotes.contains("origin") { return "origin" }
        return remotes.count == 1 ? remotes[0] : nil
    }

    /// Plain `git push` when the branch is published, otherwise publishes it to the remote
    /// `publishRemote` picks and sets the upstream, in place of the base it may have tracked so far.
    /// Nothing here can prompt: stdin is /dev/null, `GIT_TERMINAL_PROMPT=0` is set, and the app has no
    /// controlling terminal for ssh or credential helpers to open.
    ///
    /// No BatchMode, unlike the unattended fetches: a push is something the user asked for, so an askpass
    /// helper they set up for their key may still show its window.
    ///
    /// `expected` is what the user was shown. A folder on another machine is not pushed without.
    /// `progress` tells how far such a push is, and what the hooks print for a folder on this Mac.
    public func push(in folder: URL, expecting expected: GitPushExpectation? = nil, progress: (@Sendable (GitRelayProgress) -> Void)? = nil) async throws {
        if folder.isRemote {
            guard let expected else {
                throw GitError(message: String(localized: "Archipel doesn't know yet which branch the machine is on. Try again in a moment."))
            }
            return try await Self.relayed(isAttended: true) { try await $0.push(in: folder, expecting: expected, progress: progress) }
        }
        let summary = try await tracking(in: folder)
        guard summary.branch != nil else {
            throw GitError(message: String(localized: "HEAD is detached. Check out a branch before pushing."))
        }
        if summary.publishedUpstream != nil {
            try await runPush(["push"], in: folder, progress: progress)
            return
        }
        let remotes = try await run(["remote"], in: folder).split(whereSeparator: \.isNewline).map(String.init)
        guard let remote = Self.publishRemote(among: remotes, goneUpstream: summary.goneUpstream ?? summary.pendingUpstream) else {
            throw GitError(message: remotes.isEmpty
                ? String(localized: "This branch has no upstream and the repository has no remote.")
                : String(localized: "This branch has no upstream, and none of the repository's remotes is named origin. Push from a terminal to choose one."))
        }
        // Also for a gone upstream: a plain push is refused under `push.default=simple` when the
        // old upstream had another name, and naming the remote and HEAD works either way.
        try await runPush(["push", "-u", remote, "HEAD"], in: folder, progress: progress)
    }

    private func runPush(_ arguments: [String], in folder: URL, progress: (@Sendable (GitRelayProgress) -> Void)?) async throws {
        let result = try await GitProcess.run(
            Self.stallOptions + arguments, in: folder, readOnly: false,
            environment: await sshEnvironment(batchMode: false, in: folder), lane: .network, onStderr: Self.lineReader(progress)
        )
        guard result.status == 0 else { throw GitError(command: "git push", output: result) }
    }

    /// Updates the remote-tracking refs so ahead/behind counts are current. Unattended unless
    /// `userInitiated`: ssh gets BatchMode so an unknown host key or a locked key fails at once
    /// instead of waiting for a prompt nobody can answer. A fetch the user asked for is treated like
    /// a push, see there. An ssh command the user chose is left alone, see `sshEnvironment`.
    public func fetch(in folder: URL, userInitiated: Bool = false, progress: (@Sendable (GitRelayProgress) -> Void)? = nil) async throws {
        if folder.isRemote {
            return try await Self.relayed(isAttended: userInitiated) { try await $0.fetch(in: folder, userInitiated: userInitiated, progress: progress) }
        }
        let environment = await sshEnvironment(batchMode: !userInitiated, in: folder)
        let result = try await GitProcess.retryingLostRefRace {
            try await GitProcess.run(
                Self.stallOptions + ["fetch", "--quiet", "--prune"], in: folder, readOnly: false,
                environment: environment, lane: userInitiated ? .network : .background
            )
        }
        guard result.status == 0 else { throw GitError(command: "git fetch", output: result) }
    }

    func sshEnvironment(batchMode: Bool, in folder: URL) async -> [String: String] {
        let configured = try? await run(["config", "--get", "core.sshCommand"], in: folder)
        return Self.sshEnvironment(
            batchMode: batchMode,
            inherited: ProcessInfo.processInfo.environment,
            configuredCommand: configured?.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// ConnectTimeout only covers the handshake. The keepalives are what end a connection that died
    /// later: ssh gives up after three unanswered ones, where it would otherwise wait on the dead
    /// socket for as long as TCP lets it.
    ///
    /// Empty when the user chose their own ssh, in the environment or as `core.sshCommand` (in the
    /// repository or any config it includes). git ranks GIT_SSH_COMMAND above both `core.sshCommand`
    /// and GIT_SSH, so setting it would replace their command, and with it the key or account it
    /// selects, by plain `ssh`. Their command then runs without our timeouts.
    static func sshEnvironment(batchMode: Bool, inherited: [String: String], configuredCommand: String?) -> [String: String] {
        guard inherited["GIT_SSH_COMMAND"] == nil, inherited["GIT_SSH"] == nil, configuredCommand?.isEmpty != false else { return [:] }
        let options = (batchMode ? ["-o BatchMode=yes"] : [])
            + ["-o ConnectTimeout=10", "-o ServerAliveInterval=15", "-o ServerAliveCountMax=3"]
        return ["GIT_SSH_COMMAND": (["ssh"] + options).joined(separator: " ")]
    }

    /// The HTTP counterpart: a transfer that moves nothing at all for a minute is aborted.
    ///
    /// Deliberately more patient than `fetch(branch:)`. While a server packs objects or runs its
    /// receive hooks, all that arrives is a few keepalive bytes every five seconds, and a limit of
    /// 1000 bytes per second would cut off a slow but healthy push or a fetch of a large repository.
    static let stallOptions = ["-c", "http.lowSpeedLimit=1", "-c", "http.lowSpeedTime=60"]

    /// Fetches, then fast-forwards the branch to its upstream. Never merges or rebases. A diverged
    /// branch is refused with an explanation, since sorting that out needs someone in a terminal.
    public func pull(in folder: URL, progress: (@Sendable (GitRelayProgress) -> Void)? = nil) async throws {
        if folder.isRemote { return try await Self.relayed(isAttended: true) { try await $0.pull(in: folder, progress: progress) } }
        let before = try await tracking(in: folder)
        guard before.branch != nil else {
            throw GitError(message: String(localized: "HEAD is detached. Check out a branch before pulling."))
        }
        guard let upstream = before.upstream else {
            if let pending = before.pendingUpstream {
                throw GitError(message: String(localized: "\(pending) doesn't exist yet, so there is nothing to pull. Publish the branch first."))
            }
            throw GitError(message: before.goneUpstream.map(Self.goneUpstreamMessage) ?? String(localized: "This branch has no upstream to pull from."))
        }
        // Only ever asked for by the user.
        try await fetch(in: folder, userInitiated: true)
        let after = try await tracking(in: folder)
        // The fetch prunes, so it can be the one that finds the branch deleted on the remote.
        // Without this the pull would end as if there had simply been nothing new.
        if let gone = after.goneUpstream { throw GitError(message: Self.goneUpstreamMessage(gone)) }
        guard after.behind > 0 else { return }
        guard after.ahead == 0 else {
            throw GitError(message: String(localized: "This branch and \(upstream) have diverged (\(after.ahead) ahead, \(after.behind) behind), so it can't be fast-forwarded. Rebase or merge in a terminal."))
        }
        try await run(["merge", "--ff-only", "@{upstream}"], in: folder, readOnly: false)
    }

    private static func goneUpstreamMessage(_ upstream: String) -> String {
        String(localized: "\(upstream) no longer exists, so there is nothing to pull. Publish the branch to push it again.")
    }

    /// Paths are relative to `folder`, not the repository root, and limited to it. Callers pass the
    /// worktree root, where the two coincide. Tracked files plus untracked ones that are not ignored,
    /// minus tracked files already deleted from the working tree.
    public func listFiles(in folder: URL) async throws -> [String] {
        async let listed = run(["ls-files", "-z", "--cached", "--others", "--exclude-standard"], in: folder, reach: .anyMachine)
        async let deletedListed = run(["ls-files", "-z", "--deleted"], in: folder, reach: .anyMachine)
        let all = GitParser.paths(try await listed)
        let deleted = Set(GitParser.paths(try await deletedListed))
        // A path can appear twice, e.g. while merge conflicts leave several index stages.
        var seen = Set<String>()
        return all.filter { !deleted.contains($0) && seen.insert($0).inserted }
    }

    public func stage(_ paths: [String], in folder: URL) async throws {
        try await run(["add", "-A"], paths: paths, in: folder)
    }

    /// `git reset` rather than `git restore --staged` because reset also works on an unborn branch.
    public func unstage(_ paths: [String], in folder: URL) async throws {
        try await run(["reset", "-q"], paths: paths, in: folder)
    }

    public func stageAll(in folder: URL) async throws {
        try await run(["add", "-A"], in: folder, readOnly: false, reach: .anyMachine)
    }

    /// By path, because a bare `git reset` also ends a merge or cherry-pick in progress and takes its
    /// conflicts for ordinary changes, markers and all.
    public func unstageAll(in folder: URL) async throws {
        let staged = try await status(in: folder).staged
        try await unstage(staged.flatMap { [$0.path] + [$0.originalPath].compactMap(\.self) }, in: folder)
    }

    /// Throws away the working tree edits of unstaged entries, leaving the index alone. Untracked
    /// files have no copy in git, so they go to the Trash where they can still be recovered.
    /// Conflicted entries are skipped: picking a side is a merge decision, not a discard. So is a
    /// folder, which is a nested repository or linked worktree and not one change to throw away, and
    /// a modified submodule, whose folder `git restore` leaves as it is.
    ///
    /// Throws before anything changed when a file git has no copy of is in the way of one it would restore.
    public func discardUnstaged(_ changes: [GitFileChange], in folder: URL) async throws {
        let changes = changes.filter { $0.kind != .conflicted && !$0.isDirectory && !$0.isModifiedSubmodule }
        // An unstaged addition is an intent-to-add entry (`git add -N`). Its index entry is empty, so
        // `restore --worktree` would "restore" the file to zero bytes and report success. The only
        // copy is the one on disk, exactly as for an untracked file.
        //
        // An unstaged rename or copy is one too: the working tree only has a name the index lacks
        // after `git add -N`, which status then pairs with a file that went missing or changed.
        let unversionedKinds: [GitChangeKind] = [.untracked, .added, .renamed, .copied]
        let unversioned = changes.filter { unversionedKinds.contains($0.kind) }
        // Before anything changes, so that a failure leaves everything in place.
        let top = unversioned.isEmpty ? nil : try await topLevel(of: folder)
        // Index first: if the entry outlived a trashed file it would read as a deletion, and
        // discarding that restores the empty file after all. Failing here leaves everything in place.
        var intended = unversioned.filter { $0.kind != .untracked }.map(\.path)
        // An intent-to-add file that was then deleted reads as a plain deletion. Restoring it would
        // bring back a file that never had content in git, empty. Dropping the entry is all there is to undo.
        let abandoned = try await intentToAddEntries(among: changes.filter { $0.kind == .deleted }.map(\.path), in: folder)
        intended += abandoned
        // A rename also took the old name away, which is tracked and comes back like any deletion.
        var tracked: [RestoredPath] = changes.compactMap { change in
            switch change.kind {
            case .untracked, .added, .copied: return nil
            case .renamed: return change.originalPath.map { RestoredPath(oldNameOf: change, $0) }
            default: return abandoned.contains(change.path) ? nil : RestoredPath(change)
            }
        }
        if let first = try await overwrites(restoring: tracked.filter(\.mayBeReplaced), trashed: unversioned.map(\.path), in: folder).first { throw first.error }
        if !intended.isEmpty {
            try await unstage(intended, in: folder)
        }
        let leftovers = if let top { try await trash(unversioned.map(\.path), top: top) } else { Leftovers() }
        tracked = try await dropping(overwritesOf: leftovers.paths, from: tracked, in: folder)
        try await run(["restore", "--worktree"], paths: tracked.map(\.path), in: folder)
        if let error = leftovers.error(unstaged: false) { throw error }
    }

    /// Which of these paths the index holds only as an intent to add (`git add -N`). Status does
    /// not say: it reports such an entry with the mode and the empty blob of a real one. What gives
    /// it away is that HEAD has no such file and the index has no addition staged for it.
    private func intentToAddEntries(among paths: [String], in folder: URL) async throws -> Set<String> {
        guard !paths.isEmpty else { return [] }
        var known = Set<String>()
        guard !folder.isRemote else {
            // Smaller, since the helper over there takes a command of 256 KB at most.
            for batch in Self.batches(paths, byteLimit: 96 * 1024) {
                known.formUnion(try await machineKnownPaths(among: batch, in: folder))
            }
            return Set(paths).subtracting(known)
        }
        let top = try await topLevel(of: folder)
        for batch in Self.batches(paths) {
            // Fails on a branch without commits, where nothing is in HEAD.
            let committed = (try? await run(["ls-tree", "-r", "-z", "--name-only", "HEAD", "--"] + batch, in: top)) ?? ""
            let staged = try await run(["diff", "--cached", "--name-only", "-z", "--diff-filter=A", "--"] + pathspecs(batch), in: top)
            known.formUnion((committed + staged).split(separator: "\0").map(String.init))
        }
        return Set(paths).subtracting(known)
    }

    /// Resets staged entries to HEAD in both index and working tree. Files HEAD has never seen
    /// (added, or the new name of a rename or copy) have nothing to be reset to. They leave the
    /// index and go to the Trash, as in `discardUnstaged`: no commit holds them, so deleting them
    /// would be final. That also covers an unborn branch, where every staged entry is an addition.
    /// Refuses like `discardUnstaged` when a file is in the way.
    public func discardStaged(_ changes: [GitFileChange], in folder: URL) async throws {
        let changes = changes.filter { $0.kind != .conflicted }
        var removed: [String] = []
        var restored: [RestoredPath] = []
        for change in changes {
            switch change.kind {
            case .added:
                removed.append(change.path)
            case .renamed, .copied:
                removed.append(change.path)
                // A copy leaves its source in place, so only a rename has an old name to bring back.
                if change.kind == .renamed, let original = change.originalPath { restored.append(RestoredPath(oldNameOf: change, original)) }
            default:
                restored.append(RestoredPath(change))
            }
        }
        if let first = try await overwrites(restoring: restored, trashed: removed, in: folder).first { throw first.error }
        var leftovers = Leftovers()
        if !removed.isEmpty {
            let top = try await topLevel(of: folder)
            // Index first, so a failure leaves the files where they are.
            try await run(["rm", "--cached", "-f", "-q"], paths: removed, in: folder)
            leftovers = try await trash(removed, top: top)
        }
        restored = try await dropping(overwritesOf: leftovers.paths, from: restored, in: folder)
        try await run(["restore", "--source=HEAD", "--staged", "--worktree"], paths: restored.map(\.path), in: folder)
        if let error = leftovers.error(unstaged: true) { throw error }
    }

    /// Runs a command that writes on all of `paths`, however many there are.
    private func run(_ arguments: [String], paths: [String], in folder: URL) async throws {
        guard !folder.isRemote else { return try await runOnMachine(arguments, paths: paths, in: folder) }
        for batch in Self.batches(paths) {
            try await run(arguments + ["--"] + pathspecs(batch), in: folder, readOnly: false)
        }
    }

    /// Splits paths over as many commands as it takes to keep each one well under the kernel's
    /// limit on arguments plus environment (1 MB). A few thousand changed files in deep folders
    /// reach it, and the command then fails before git even starts.
    ///
    /// The count is limited too: Process refuses more than 4096 arguments however short they are,
    /// and very short paths would get close to that within the byte limit.
    static func batches(_ paths: [String], byteLimit: Int = 128 * 1024, countLimit: Int = 2000) -> [[String]] {
        var batches: [[String]] = []
        var size = 0
        for path in paths {
            // The pathspec magic in front, the terminator and the pointer to it.
            let cost = path.utf8.count + 32
            if batches.isEmpty || size + cost > byteLimit || batches[batches.count - 1].count >= countLimit {
                batches.append([])
                size = 0
            }
            batches[batches.count - 1].append(path)
            size += cost
        }
        return batches
    }

    func topLevel(of folder: URL) async throws -> URL {
        let top = try await run(["rev-parse", "--show-toplevel"], in: folder, reach: .anyMachine).trimmingCharacters(in: .newlines)
        guard let url = RemotePath.folder(at: top, sameMachineAs: folder) else { throw RemoteFolderError() }
        return url
    }

    /// Files and links only. A folder that gets here is a repository of its own (a staged
    /// gitlink, say), possibly with agents at work in it, and stays where it is.
    ///
    /// A file that cannot be trashed does not stop the rest. By now its index entry is gone and
    /// nothing is lost, so the discard carries on and the caller reports what stayed behind.
    private func trash(_ paths: [String], top: URL) async throws -> Leftovers {
        var leftovers = Leftovers()
        if let place = RemotePath(top) {
            leftovers.isOnMachine = true
            let prefix = place.absolutePath == "/" ? "/" : place.absolutePath + "/"
            // Nil for a path no worktree has, such as `../x`, which only a lying machine lists.
            let items = paths.map { RemotePath(machine: place.machine, absolutePath: prefix + $0)?.url(isDirectory: false) }
            let left = Set(try await RemoteTrash.trash(items.compactMap(\.self), in: top, skipsFolders: true).map(\.url))
            leftovers.paths = zip(paths, items).compactMap { path, item in item.map(left.contains) ?? true ? path : nil }
            return leftovers
        }
        for path in paths {
            let url = top.appending(path: path)
            // Asked about the item itself, so a link is trashed whether or not it leads anywhere.
            guard let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType,
                  type != .typeDirectory else { continue }
            do {
                try moveToTrash(url)
            } catch {
                leftovers.paths.append(path)
                // Network shares and some external volumes have no Trash at all.
                let cocoa = error as NSError
                let hasNoTrash = cocoa.domain == NSCocoaErrorDomain && cocoa.code == NSFeatureUnsupportedError
                if !hasNoTrash, leftovers.otherReason == nil { leftovers.otherReason = error.localizedDescription }
            }
        }
        return leftovers
    }

    /// The files a discard meant for the Trash that are still in their folder.
    private struct Leftovers {
        var paths: [String] = []
        /// Why, in the system's words, unless the volume simply has no Trash.
        var otherReason: String?
        var isOnMachine = false

        /// `unstaged` when the files also left the index on the way, which the user should know:
        /// they now show up as untracked.
        func error(unstaged: Bool) -> GitError? {
            guard let first = paths.first else { return nil }
            let single = paths.count == 1
            let subject = single ? (first as NSString).lastPathComponent : String(localized: "\(paths.count) files")
            let outcome = (single ? String(localized: "was ") : String(localized: "were ")) + (unstaged ? String(localized: "unstaged and left in place") : String(localized: "left in place"))
            if isOnMachine {
                return GitError(message: String(localized: "\(subject) \(outcome) because the machine couldn't move \(single ? String(localized: "it") : String(localized: "them")) to its trash."))
            }
            guard let otherReason else {
                return GitError(message: String(localized: "\(subject) \(outcome) because this volume has no Trash."))
            }
            return GitError(message: String(localized: "\(subject) \(outcome) because \(single ? String(localized: "it") : String(localized: "they")) couldn't be moved to the Trash: \(otherReason)"))
        }
    }

    public func diff(path: String, staged: Bool, in folder: URL) async throws -> String {
        let base = ["diff", "--no-color", "--no-ext-diff"]
        if staged {
            return try await run(base + ["--cached", "--"] + pathspecs([path]), in: folder, reach: .anyMachine, limits: .diff)
        }
        if folder.isRemote {
            guard let diff = try await machineDiff(ofUnstaged: path, options: Array(base.dropFirst()), limits: .diff, in: folder) else {
                throw GitError(message: String(localized: "\(path) doesn't exist on the machine."))
            }
            return diff
        }
        let tracked = try await run(["ls-files", "--"] + pathspecs([path]), in: folder)
        if !tracked.isEmpty {
            return try await run(base + ["--"] + pathspecs([path]), in: folder)
        }
        // --no-index takes real file paths, not pathspecs, and exits 1 whenever the files differ.
        let top = try await topLevel(of: folder)
        if let link = untrackedLinkDiff(path, in: top) { return link }
        try refuseFolder(path, in: top)
        return try await run(base + ["--no-index", "--", "/dev/null", path], in: top, acceptedExitCodes: [0, 1])
    }

    /// The diff of the whole repository as text, cut to at most `maxBytes` bytes at a line boundary.
    /// Staged is the index against HEAD; otherwise it is the working tree against HEAD, which is
    /// everything a commit of all changes would take, except untracked files: git leaves those out,
    /// so a caller lists them separately. Binary files appear as git's one-line "Binary files differ".
    /// A repository without commits has no HEAD to compare with, so unstaged is empty there, while
    /// staged still shows every addition.
    ///
    /// `GitProcess` reads all of stdout, so the cap is applied afterwards. That is acceptable for
    /// a diff of the changes a person is about to commit, and the cap exists for what a model can
    /// take in, not to protect memory.
    public func diffText(staged: Bool, contextLines: Int = 1, maxBytes: Int, in root: URL) async throws -> String {
        guard maxBytes > 0 else { return "" }
        var arguments = ["diff", "--no-color", "--no-ext-diff", "-U\(max(0, contextLines))"]
        if root.isRemote {
            // One more than fits, which tells that something was cut off.
            let limit = min(maxBytes, GitProcess.MachineLimits.diff.bytes / 2)
            let text = try await machineOutput(of: arguments + [staged ? "--cached" : "HEAD", "--"], needsHead: !staged, maxBytes: limit + 1, in: root)
            return Self.truncatedAtLine(text, maxBytes: limit)
        }
        if staged {
            arguments.append("--cached")
        } else {
            guard await refExists("HEAD", in: root) else { return "" }
            arguments.append("HEAD")
        }
        let text = try await run(arguments + ["--"], in: root)
        return Self.truncatedAtLine(text, maxBytes: maxBytes)
    }

    /// The subjects of the last `count` commits on HEAD, newest first. Empty on a branch without commits.
    public func recentSubjects(count: Int, in root: URL) async throws -> [String] {
        try await subjects(["log", "-n", String(count), "--format=%s"], count: count, in: root)
    }

    /// The subjects of the commits on HEAD that `base` does not have, newest first, at most `count`.
    /// Throws when `base` is not a ref here.
    public func subjectsAhead(of base: String, count: Int, in root: URL) async throws -> [String] {
        try await subjects(["log", "-n", String(count), "--format=%s", "\(base)..HEAD", "--"], count: count, in: root)
    }

    private func subjects(_ arguments: [String], count: Int, in root: URL) async throws -> [String] {
        guard count > 0 else { return [] }
        let output: String
        if root.isRemote {
            output = try await machineOutput(of: arguments, needsHead: true, maxBytes: 1 << 20, in: root)
        } else {
            guard await refExists("HEAD", in: root) else { return [] }
            output = try await run(arguments, in: root)
        }
        return output.split(separator: "\n").map(String.init)
    }

    /// Cutting at a newline also cuts between characters: a newline byte never occurs inside a
    /// multi-byte UTF-8 sequence, so the kept bytes always decode whole.
    private static func truncatedAtLine(_ text: String, maxBytes: Int) -> String {
        let bytes = text.utf8
        guard bytes.count > maxBytes else { return text }
        let head = Array(bytes.prefix(maxBytes))
        guard let newline = head.lastIndex(of: 0x0A) else { return "" }
        return String(decoding: head[...newline], as: UTF8.self)
    }

    /// The diff of an untracked symlink, written the way git shows a tracked one: a new file whose
    /// only line is where the link points. `diff --no-index` cannot be asked, because it follows
    /// the link. For one that leads to a folder it then fails with exit code 1, the code it also
    /// uses for "the files differ", and the link reads as having no changes.
    private func untrackedLinkDiff(_ path: String, in top: URL) -> String? {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: top.appending(path: path).path) else { return nil }
        return Self.linkDiff(path, target: target)
    }

    static func linkDiff(_ path: String, target: String) -> String {
        """
            diff --git \(quotedForDiffHeader("a/" + path)) \(quotedForDiffHeader("b/" + path))
            new file mode 120000
            --- /dev/null
            +++ \(quotedForDiffHeader("b/" + path))
            @@ -0,0 +1 @@
            +\(target)
            \\ No newline at end of file

            """
    }

    /// git puts a path in quotes when it holds something a diff header cannot carry as it is.
    private static func quotedForDiffHeader(_ path: String) -> String {
        guard path.unicodeScalars.contains(where: { $0.value < 0x20 || $0 == "\"" || $0 == "\\" || $0.value == 0x7F }) else { return path }
        var quoted = "\""
        for scalar in path.unicodeScalars {
            switch scalar {
            case "\"": quoted += "\\\""
            case "\\": quoted += "\\\\"
            case "\n": quoted += "\\n"
            case "\t": quoted += "\\t"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F:
                quoted += "\\" + String(scalar.value, radix: 8).leftPadded(to: 3)
            default: quoted.unicodeScalars.append(scalar)
            }
        }
        return quoted + "\""
    }

    /// Status lists every untracked file on its own, so the one folder it can report is a repository
    /// nested in this one, which git will not look into. `diff --no-index` against a folder fails
    /// with exit code 1, the same code it uses for "the files differ", so this has to be caught
    /// before it runs or the folder reads as having no changes.
    private func refuseFolder(_ path: String, in top: URL) throws {
        let folder = top.appending(path: path)
        // lstat, so a symlink to a folder still diffs as the link it is.
        let type = try? FileManager.default.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType
        guard type == .typeDirectory else { return }
        let isRepository = FileManager.default.fileExists(atPath: folder.appending(path: ".git").path)
        throw Self.folderRefusal(path, isRepository: isRepository)
    }

    static func folderRefusal(_ path: String, isRepository: Bool) -> GitError {
        let name = path.hasSuffix("/") ? String(path.dropLast()) : path
        return GitError(message: isRepository
            ? String(localized: "\(name) is a nested Git repository. Open it as its own project to see its changes.")
            : String(localized: "\(name) is a folder, not a file."))
    }

    /// The whole file as one hunk, for showing a full comparison, unless `contextLines` asks for less. Staged compares HEAD with the index,
    /// unstaged compares the index with the working tree, and an untracked file comes back as added.
    /// Returns nil when there is no difference.
    ///
    /// One git call yields both sides, so they always come from the same moment even while an agent
    /// keeps writing.
    ///
    /// `originalPath` is the old name of a staged rename, as status reports it. Passing it saves the
    /// rename detection over the whole index that is otherwise needed to find it.
    public func fileDiff(
        path: String,
        staged: Bool,
        contextLines: Int? = nil,
        originalPath: String? = nil,
        in folder: URL
    ) async throws -> GitFileDiff? {
        try await fileDiff(path: path, staged: staged, contextLines: contextLines, origin: originalPath.map { .known($0) } ?? .detect, in: folder)
    }

    /// For a change that came from `status(in:)`, which has already settled whether it is a rename,
    /// so no staged diff needs to detect that again. A copy has an origin too, but its source is
    /// a file of its own that must stay out of the pathspec.
    public func fileDiff(for change: GitFileChange, staged: Bool, contextLines: Int? = nil, in folder: URL) async throws -> GitFileDiff? {
        try await fileDiff(path: change.path, staged: staged, contextLines: contextLines, origin: .known(change.kind == .renamed ? change.originalPath : nil), in: folder)
    }

    private enum RenameOrigin {
        case detect
        case known(String?)
    }

    private func fileDiff(path: String, staged: Bool, contextLines: Int?, origin: RenameOrigin, in folder: URL) async throws -> GitFileDiff? {
        // Explicit prefixes and no textconv keep the output parseable whatever the user's diff config says.
        let base = ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/",
                    "--unified=\(contextLines ?? Self.wholeFileContext)"]
        // A preview of a few lines is not worth waiting for megabytes.
        let limits = contextLines == nil ? GitProcess.MachineLimits.diff : GitProcess.MachineLimits(bytes: 2 << 20)
        let output: String
        if folder.isRemote, !staged {
            guard let diff = try await machineDiff(ofUnstaged: path, options: Array(base.dropFirst()), limits: limits, in: folder) else { return nil }
            output = diff
        } else if staged {
            // A pathspec of just the new name would hide the rename, so its source has to be named too.
            let source: String?
            var known: String?
            switch origin {
            case .known(let original):
                source = original
            case .detect where folder.isRemote:
                let (original, diff) = try await machineStagedDiff(of: path, options: Array(base.dropFirst()), limits: limits, in: folder)
                source = original
                if original == nil { known = diff }
            case .detect:
                let renames = try await run(["diff", "--cached", "--name-status", "-z", "-M", "--diff-filter=R"], in: folder)
                source = GitParser.renameOrigin(of: path, in: renames)
            }
            if let known {
                output = known
            } else {
                output = try await run(
                    base + ["--cached", "-M", "--"] + pathspecs([path] + [source].compactMap(\.self)), in: folder, reach: .anyMachine, limits: limits
                )
            }
        } else if try await !run(["ls-files", "--"] + pathspecs([path]), in: folder).isEmpty {
            output = try await run(base + ["--"] + pathspecs([path]), in: folder)
        } else {
            let topURL = try await topLevel(of: folder)
            if let link = untrackedLinkDiff(path, in: topURL) {
                output = link
            } else {
                guard FileManager.default.fileExists(atPath: topURL.appending(path: path).path) else { return nil }
                try refuseFolder(path, in: topURL)
                output = try await run(base + ["--no-index", "--", "/dev/null", path], in: topURL, acceptedExitCodes: [0, 1])
            }
        }
        let diffs = GitParser.fileDiffs(output)
        // A staged rename is one diff. Asking by name guards against a second pathspec bringing its own along.
        return diffs.first { $0.newPath == path } ?? diffs.first
    }

    /// Large enough that any text file fits in a single hunk.
    private static let wholeFileContext = 100_000_000

    /// The size in bytes of the larger of the two versions `fileDiff` would compare, found without
    /// reading either. A whole-file diff holds both in full, so a viewer asks this first and turns
    /// down a file it could not show anyway, such as a log an agent keeps writing to.
    public func fileDiffSize(path: String, staged: Bool, in folder: URL) async throws -> Int64 {
        if folder.isRemote { return try await machineFileDiffSize(path: path, staged: staged, in: folder) }
        let top = try await topLevel(of: folder)
        // `:0:path` and `HEAD:path` name paths from the top of the repository. The stage is spelled
        // out because a bare `:2:notes.txt` is not a file of that name but stage 2 of `notes.txt`.
        func blobSize(_ object: String) async throws -> Int64 {
            // A path missing from the index or from HEAD is a new file there, not an error.
            let size = try await run(["cat-file", "-s", object], in: top, acceptedExitCodes: [0, 128])
            return Int64(size.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }
        let index = try await blobSize(":0:" + path)
        if staged { return max(index, try await blobSize("HEAD:" + path)) }
        // The working tree file itself, not what a symlink points to: a link diffs as its target path.
        let attributes = try? FileManager.default.attributesOfItem(atPath: top.appending(path: path).path)
        let working = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        return max(index, working)
    }

    /// Status paths are relative to the repository root, so pin them there with `top`, and use `literal`
    /// so names containing `*`, `?` or `[` are not treated as globs.
    func pathspecs(_ paths: [String]) -> [String] {
        paths.map { ":(top,literal)" + $0 }
    }

    @discardableResult
    func run(
        _ arguments: [String],
        in folder: URL,
        readOnly: Bool = true,
        acceptedExitCodes: Set<Int32> = [0],
        lane: GitProcess.Lane = .local,
        reach: GitProcess.Reach = .thisMac,
        limits: GitProcess.MachineLimits = .list
    ) async throws -> String {
        let result = try await GitProcess.run(arguments, in: folder, readOnly: readOnly, lane: lane, reach: reach, limits: limits)
        guard acceptedExitCodes.contains(result.status) else {
            throw GitError(command: "git \(arguments.first ?? "")", output: result)
        }
        return result.stdout
    }
}

extension GitError {
    /// git and gh explain themselves on stderr; the exit code is all that is left when they don't.
    init(command: String, output: GitProcess.Output) {
        if let lock = output.lockedIndex {
            self.init(lockedIndex: lock)
            return
        }
        let stderr = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(message: stderr.isEmpty ? String(localized: "\(command) failed with exit code \(output.status)") : stderr)
    }

    /// "nothing to commit" and the reasons for it go to stdout.
    init(commitFailure output: GitProcess.Output) {
        let stdout = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if output.stderr.allSatisfy(\.isWhitespace), !stdout.isEmpty { self.init(message: stdout) } else { self.init(command: "git commit", output: output) }
    }

    /// `git worktree add` wraps its one useful line in progress output ("Preparing worktree…")
    /// and advice ("hint: …"), which is a lot of noise in a sheet. Keeps only the fatal/error lines,
    /// without their prefix.
    init(worktreeAddFailure output: GitProcess.Output) {
        let reasons = output.stderr.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            for prefix in ["fatal: ", "error: "] where line.hasPrefix(prefix) {
                let reason = line.dropFirst(prefix.count)
                return reason.prefix(1).uppercased() + reason.dropFirst()
            }
            return nil
        }
        if reasons.isEmpty {
            self.init(command: "git worktree", output: output)
        } else {
            self.init(message: reasons.joined(separator: "\n"))
        }
    }

    /// A refused switch lists the conflicting files on the lines after "error:", so unlike
    /// `worktree add` we keep plain lines and only drop the hints and the trailing "Aborting".
    init(switchFailure output: GitProcess.Output) {
        if let lock = output.lockedIndex {
            self.init(lockedIndex: lock)
            return
        }
        let lines = output.stderr.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            if line.hasPrefix("hint: ") || line == "hint:" || line == "Aborting" { return nil }
            for prefix in ["fatal: ", "error: "] where line.hasPrefix(prefix) {
                let reason = line.dropFirst(prefix.count)
                return reason.prefix(1).uppercased() + reason.dropFirst()
            }
            // git indents the file list with a tab, which a sheet draws far too wide.
            return line.hasPrefix("\t") ? "    " + line.drop { $0 == "\t" } : String(line)
        }
        if lines.isEmpty {
            self.init(command: "git switch", output: output)
        } else {
            self.init(message: lines.joined(separator: "\n"))
        }
    }
}

enum GitProcess {
    struct Output: Sendable {
        var status: Int32
        var stdout: String
        var stderr: String
        /// Whether a status of 1 is git's own. A commit or push also ends with it when a hook said no.
        var failsWithoutHooks = false
    }

    static let gitExecutable = URL(filePath: "/usr/bin/git")

    /// Which queue a process waits in. Fetches and pushes can sit on a dead connection for many
    /// seconds; in a lane of their own they cannot use up the slots that status polls and the
    /// user's stage or commit need. Pull request lookups run one per worktree in the background,
    /// so they get their own lane too and a push never queues behind them. The app's own
    /// fetches have one as well, since there is one per project when the app comes forward.
    enum Lane: Sendable {
        case local, network, lookup, background

        fileprivate var limiter: ProcessLimiter {
            switch self {
            case .local: GitProcess.localLimiter
            case .network: GitProcess.networkLimiter
            case .lookup: GitProcess.lookupLimiter
            case .background: GitProcess.backgroundLimiter
            }
        }
    }

    /// Where a call may run. An operation has to be written for a folder on another machine: one that
    /// also looks at the disk, or makes sense of a path git printed, would mix up the two.
    enum Reach: Sendable {
        case thisMac
        /// The machine the folder is on, over its `RemoteCommandRunner`.
        case anyMachine
    }

    private static let localLimiter = ProcessLimiter(limit: 8)
    private static let networkLimiter = ProcessLimiter(limit: 4)
    private static let lookupLimiter = ProcessLimiter(limit: 4)
    private static let backgroundLimiter = ProcessLimiter(limit: 2)

    /// See `GitClient.resolveSearchPATH`.
    static let searchPATH = SearchPATH()

    /// See `GitClient.discardInto`. Nil means the system Trash.
    static let trashFolder = Mutex<URL?>(nil)

    static func moveToTrash(_ url: URL) throws {
        guard let folder = trashFolder.withLock({ $0 }) else {
            return try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
        try move(url, into: folder)
    }

    static func move(_ url: URL, into folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var destination = folder.appending(path: url.lastPathComponent)
        // The Trash keeps both when a name is taken, and so must this: a second discard of a
        // file with the same name is not a reason to fail.
        if FileManager.default.fileExists(atPath: destination.path) {
            destination = folder.appending(path: "\(UUID().uuidString) \(url.lastPathComponent)")
        }
        try FileManager.default.moveItem(at: url, to: destination)
    }

    /// How long a local command that only reads may run before it is stopped. Such a command holds
    /// one of the few local slots until git exits, so a handful stuck on a dead network share or a
    /// hung fsmonitor hook would otherwise starve every stage and commit in healthy repositories
    /// too. Two minutes is far beyond a status or diff of even a very large repository on a cold
    /// cache, which take seconds to tens of seconds. Commands that write get no limit: a long
    /// commit hook or a big checkout is legitimate, and stopping one halfway is worse than waiting.
    static let localReadTimeout: Duration = .seconds(120)

    /// `environment` is layered over the defaults below. For a folder on another machine `searchPATH`,
    /// `lane`, `isStoppable` and `onStderr` mean nothing: those are about this Mac and the network it is
    /// on. `limits` only mean something there.
    static func run(
        _ arguments: [String],
        in folder: URL,
        readOnly: Bool,
        environment extra: [String: String] = [:],
        lane: Lane = .local,
        searchPATH: SearchPATH = GitProcess.searchPATH,
        readTimeout: Duration = GitProcess.localReadTimeout,
        reach: Reach = .thisMac,
        limits: MachineLimits = .list,
        isStoppable: Bool = false,
        onStderr: (@Sendable (Data) -> Void)? = nil
    ) async throws -> Output {
        // Only post-merge comes after a fast-forward, and it has no say in the status.
        let failsWithoutHooks = arguments.first == "merge"
        if folder.isRemote, reach == .anyMachine {
            guard let place = RemotePath(folder) else { throw RemoteFolderError() }
            let attempt = { try await runRemotely(arguments, in: place, readOnly: readOnly, environment: extra, timeout: readOnly ? readTimeout : nil, limits: limits) }
            return readOnly ? try await attempt() : try await retryingIndexLock(failsWithoutHooks: failsWithoutHooks, attempt)
        }
        var environment = ["GIT_TERMINAL_PROMPT": "0"].merging(extra) { _, new in new }
        if readOnly {
            // Keeps status from taking index.lock to refresh the index, which would race an agent's own git commands.
            environment["GIT_OPTIONAL_LOCKS"] = "0"
        }
        if environment["PATH"] == nil {
            // A command that writes can run hooks and filters, which is what the PATH is for, so
            // it waits for a resolution that is under way. A read takes what is known and goes.
            let path: String?
            if readOnly { path = searchPATH.known } else { path = await searchPATH.value() }
            if let path { environment["PATH"] = path }
        }
        let timeout = readOnly && lane == .local ? readTimeout : nil
        let finalEnvironment = environment
        let attempt = {
            // Without core.quotepath=false, diff headers escape non-ASCII file names as octal.
            try await run(
                gitExecutable, ["-c", "core.quotepath=false"] + arguments, in: folder, environment: finalEnvironment, lane: lane,
                timeout: timeout, isStoppable: isStoppable, onStderr: onStderr
            )
        }
        do {
            return readOnly ? try await attempt() : try await retryingIndexLock(failsWithoutHooks: failsWithoutHooks, attempt)
        } catch is TimedOut {
            let seconds = Int(readTimeout.components.seconds)
            throw GitError(message: String(localized: "git \(arguments.first ?? "") didn't finish within \(seconds) seconds and was stopped."))
        }
    }

    /// Thrown by `run` when its `timeout` ran out and the process was stopped.
    struct TimedOut: Error {}

    /// Runs on a GCD thread so the blocking reads never tie up the caller or the cooperative pool.
    /// `environment` is layered over the app's own environment.
    ///
    /// Callers wait for a slot in their lane before a thread is taken. Every worktree polls on its
    /// own, so a burst of a few hundred calls is normal, and letting each one block a thread
    /// exhausts the GCD pool (64 threads), along with the process's file descriptors.
    ///
    /// Cancelling the calling task stops a process that talks to the network, and the call throws
    /// `CancellationError`. Local commands run to the end regardless: they are quick, half of them
    /// write to the repository, and the views that poll them are cancelled every time the app
    /// leaves the foreground, where a killed status or diff would only surface as an error. With
    /// `isStoppable` a local command is stopped as well, for one the user can wait on for a long time.
    ///
    /// Stopping is what Ctrl-C does in a terminal, see `Child.interrupt`. The call returns once the
    /// hooks have ended too, which can still be putting files back when git itself is gone.
    ///
    /// A process still running `timeout` after it started is stopped, and the call throws
    /// `TimedOut`. That is what frees the slot of a local read that hangs, which cancellation
    /// does not do. The time spent waiting for a slot does not count.
    ///
    /// `onStderr` sees each chunk as it is read, on the reading thread, for progress that has to
    /// show while the command runs. The returned output still holds all of stderr.
    static func run(
        _ executable: URL,
        _ arguments: [String],
        in folder: URL,
        environment: [String: String],
        lane: Lane = .local,
        timeout: Duration? = nil,
        isStoppable: Bool = false,
        onStderr: (@Sendable (Data) -> Void)? = nil
    ) async throws -> Output {
        // Here because every git and gh call comes through, whoever made the client. `Process` raises
        // an exception nothing can catch for a working folder that is not a file URL, and paths
        // among the arguments have lost their URL already.
        try folder.requireLocal()
        for argument in arguments { try RemotePath.requireLocal(path: argument) }
        let limiter = lane.limiter
        await limiter.acquire()
        let child = Child()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = Result {
                        try runBlocking(executable, arguments, in: folder, environment: environment, child: child, timeout: timeout, onStderr: onStderr)
                    }
                    // Before resuming, so the slot is never held by a call whose caller is already running again.
                    limiter.release()
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            if lane != .local || isStoppable { child.cancel() }
        }
    }

    private static func runBlocking(
        _ executable: URL,
        _ arguments: [String],
        in folder: URL,
        environment overrides: [String: String],
        child: Child,
        timeout: Duration?,
        onStderr: (@Sendable (Data) -> Void)?
    ) throws -> Output {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.environment = ProcessInfo.processInfo.environment.merging(overrides) { _, new in new }

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr

        // Cancelled while it waited for its slot: no point in starting at all.
        guard !child.isCancelled else { throw CancellationError() }
        do {
            try process.run()
        } catch {
            throw GitError(message: error.localizedDescription)
        }
        child.started(process)

        // DispatchTime does not count while the Mac sleeps, so waking up never reads as a hang.
        let timer = timeout.map { timeout in
            let (seconds, attoseconds) = timeout.components
            let item = DispatchWorkItem { child.timeOut() }
            let interval = DispatchTimeInterval.nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + interval, execute: item)
            return item
        }
        let (outputData, errorData) = collect(stdout.fileHandleForReading, stderr.fileHandleForReading, of: process, onStderr: onStderr)
        process.waitUntilExit()
        timer?.cancel()
        child.waitForGroup()
        switch child.finished() {
        case .exited: break
        case .cancelled: throw CancellationError()
        case .timedOut: throw TimedOut()
        }

        return Output(
            status: process.terminationStatus,
            stdout: String(decoding: outputData, as: UTF8.self),
            stderr: String(decoding: errorData, as: UTF8.self)
        )
    }

    /// Reads both pipes until they close, or until the process is gone and they have fallen silent.
    ///
    /// Both in one `poll` loop: if the child fills one pipe while we block reading the other, both
    /// sides hang. And not simply to end of file, because that only comes once every process
    /// holding the pipe has exited. An ssh ControlPersist master or a credential helper daemon
    /// started by git inherits it and lives on for minutes after git itself is done.
    private static func collect(
        _ stdout: FileHandle, _ stderr: FileHandle, of process: Process, onStderr: (@Sendable (Data) -> Void)?
    ) -> (stdout: Data, stderr: Data) {
        var descriptors = [stdout, stderr].map { pollfd(fd: $0.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        var collected = [Data(), Data()]
        var scratch = [UInt8](repeating: 0, count: 64 * 1024)
        // Set once the process is seen to have exited. Whatever it wrote is in the pipes by then,
        // so the deadline only bounds how long a straggler that keeps writing can hold us up.
        //
        // Not a continuous clock: that one keeps counting while the Mac sleeps, and waking up
        // would look like a second of silence.
        var deadline: SuspendingClock.Instant?
        let clock = SuspendingClock()

        while descriptors.contains(where: { $0.fd >= 0 }) {
            if deadline == nil, !process.isRunning { deadline = clock.now + .seconds(1) }
            let ready = poll(&descriptors, nfds_t(descriptors.count), 50)
            if ready < 0, errno != EINTR { break }
            if deadline != nil, ready == 0 { break }
            guard ready > 0 else { continue }
            // Decided before reading but acted on after it. A deadline that passed while we were
            // stalled says nothing about the pipes, which can still hold the end of git's own
            // output; one read takes all of it, a pipe never buffering more than `scratch` holds.
            let isOverdue = deadline.map { clock.now >= $0 } ?? false

            for index in descriptors.indices where descriptors[index].revents != 0 {
                let count = scratch.withUnsafeMutableBytes { read(descriptors[index].fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    collected[index].append(contentsOf: scratch[..<count])
                    if index == 1, let onStderr { onStderr(Data(scratch[..<count])) }
                } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                    // poll skips negative descriptors, which is how a closed pipe leaves the set.
                    descriptors[index].fd = -1
                }
            }
            if isOverdue { break }
        }
        return (collected[0], collected[1])
    }

    /// Lets the cancellation handler, which runs on whatever thread cancels the task, and the
    /// timeout reach the process that a GCD thread is running.
    private final class Child: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false
        private var interrupted = false
        private var timedOut = false
        /// The process group of an interrupted process, while anything in it may still run.
        private var group: pid_t?

        var isCancelled: Bool { lock.withLock { cancelled } }

        func started(_ process: Process) {
            lock.withLock {
                self.process = process
                // The cancellation came between the check and the launch.
                if cancelled { interrupt(process) }
            }
        }

        func cancel() {
            lock.withLock {
                cancelled = true
                if let process { interrupt(process) }
            }
        }

        func timeOut() {
            lock.withLock {
                guard let process, process.isRunning else { return }
                interrupt(process)
                timedOut = true
            }
        }

        /// How long a hook has to clean up. After that it is one that ignores the interrupt, as a shell
        /// makes its background jobs do. Generous, because ending pre-commit too early leaves the
        /// user's unstaged changes out of the working tree, and a busy Mac is slow to put them back.
        private static let gracePeriod = 15

        /// SIGINT and not SIGTERM: pre-commit takes unstaged changes out of the working tree while it runs,
        /// and only puts them back when it is interrupted.
        ///
        /// The whole group, which `Process` gives each child: git would end alone and leave the test
        /// suite its hook started running.
        private func interrupt(_ process: Process) {
            guard process.isRunning, !interrupted else { return }
            interrupted = true
            let pid = process.processIdentifier
            guard getpgid(pid) == pid, killpg(pid, SIGINT) == 0 else { return process.terminate() }
            group = pid
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(Self.gracePeriod)) { [self] in
                lock.withLock { if let group { _ = killpg(group, SIGTERM) } }
            }
        }

        /// Call after git has exited. Gives up on a process that SIGTERM doesn't end either.
        func waitForGroup() {
            let clock = SuspendingClock()
            let deadline = clock.now + .seconds(2 * Self.gracePeriod)
            while let group = lock.withLock({ group }), clock.now < deadline, killpg(group, 0) == 0 { usleep(20_000) }
            // The number can go to another process once the group is empty.
            lock.withLock { group = nil }
        }

        enum Ending {
            case exited, cancelled, timedOut
        }

        /// Anything but `exited` when the process was told to stop while it ran. Its output is then
        /// cut short and not worth returning. A cancellation that only arrives once git has exited
        /// changes nothing about what git did, and reporting it would turn a finished push into an error.
        func finished() -> Ending {
            lock.withLock {
                process = nil
                if timedOut { return .timedOut }
                return interrupted ? .cancelled : .exited
            }
        }
    }
}

/// The PATH for git and what it starts, which arrives some time after launch.
final class SearchPATH: Sendable {
    private enum State {
        case inherited
        case resolving(Task<String, Never>)
        case known(String)
    }

    private let state = Mutex(State.inherited)

    func resolve(_ resolve: @escaping @Sendable () async -> String) {
        let task = Task.detached { await resolve() }
        state.withLock { $0 = .resolving(task) }
        Task.detached { [self] in
            let path = await task.value
            state.withLock { state in
                // Unless a later call has replaced this resolution in the meantime.
                if case .resolving(let current) = state, current == task { state = .known(path) }
            }
        }
    }

    /// Nil until the resolution has finished, and when it came back empty.
    var known: String? {
        guard case .known(let path) = state.withLock({ $0 }), !path.isEmpty else { return nil }
        return path
    }

    /// Like `known`, but waits for a resolution that is still running.
    func value() async -> String? {
        let path: String
        switch state.withLock({ $0 }) {
        case .inherited: return nil
        case .known(let known): path = known
        case .resolving(let task): path = await task.value
        }
        return path.isEmpty ? nil : path
    }
}

/// A counting semaphore whose waiters suspend instead of blocking a thread. First come, first served.
final class ProcessLimiter: Sendable {
    private struct State {
        var available: Int
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state: Mutex<State>

    init(limit: Int) {
        state = Mutex(State(available: limit))
    }

    func acquire() async {
        await withCheckedContinuation { continuation in
            let acquired = state.withLock { state in
                guard state.available > 0 else {
                    state.waiters.append(continuation)
                    return false
                }
                state.available -= 1
                return true
            }
            if acquired { continuation.resume() }
        }
    }

    /// Hands the slot straight to the longest waiter, so it never shows as free in between.
    func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.waiters.isEmpty else {
                state.available += 1
                return nil
            }
            return state.waiters.removeFirst()
        }
        next?.resume()
    }
}

private extension String {
    func leftPadded(to length: Int) -> String {
        String(repeating: "0", count: max(0, length - count)) + self
    }
}
