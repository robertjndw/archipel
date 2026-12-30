import Foundation

/// Points in a worktree's history that an orchestrator run can name later: where a task started,
/// what a milestone changed. A reviewer diffs between two of them, and a resumed task is told
/// where it began.
extension GitClient {
    /// Where a run keeps its snapshots. Under `refs/` so git never collects them, outside
    /// `refs/heads` and `refs/tags` so no branch list and no ordinary push or fetch shows them.
    /// A mirror push, or a refspec that names every ref, would send them along, which is one more
    /// reason they are removed with their run.
    public static func checkpointRefPrefix(runID: UUID) -> String {
        "refs/archipel/runs/\(runID.uuidString.lowercased())/"
    }

    public static func checkpointRef(runID: UUID, index: Int) -> String {
        checkpointRefPrefix(runID: runID) + String(index)
    }

    /// The commit HEAD names, or nil on an unborn branch or outside a repository.
    public func headCommit(in folder: URL) async -> String? {
        guard let output = try? await run(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], in: folder, reach: .anyMachine) else { return nil }
        let sha = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return sha.isEmpty ? nil : sha
    }

    /// Records the working tree as it is now, untracked files included and ignored ones not, as a
    /// commit that `ref` keeps alive, and returns its id.
    ///
    /// Nothing the user can see changes: the tree is built in an index of its own, so the real
    /// index, HEAD and the branch stay exactly as they were. That is the point of a snapshot over a
    /// commit: the run's changes remain uncommitted work the user reviews and commits themselves.
    public func snapshotCheckpoint(ref: String, message: String, in folder: URL) async throws -> String {
        if folder.isRemote { return try await machineSnapshotCheckpoint(ref: ref, message: message, in: folder) }
        let tree = try await snapshotTree(in: folder)
        let commit = try await snapshotCommit(tree: tree, message: message, in: folder)
        try await run(["update-ref", ref, commit], in: folder, readOnly: false)
        return commit
    }

    /// The tree a snapshot of the working tree would hold, written to the object database without
    /// touching the real index.
    ///
    /// `thorough` is for a snapshot that precedes deleting the folder, where a file it misses is
    /// gone for good. Files the user marked assume-unchanged or skip-worktree are then read like
    /// any other, since git otherwise keeps their index version and drops the edits, and the
    /// fsmonitor and untracked caches are not trusted to say what changed.
    func snapshotTree(in folder: URL, thorough: Bool = false) async throws -> String {
        try await withScratchIndex(of: folder) { environment in
            var environment = environment
            if thorough {
                try await revealHiddenEdits(in: folder, environment: environment)
                environment.merge(Self.uncachedScan) { _, new in new }
            }
            try await checkpointGit(["add", "-A"], in: folder, environment: environment)
            return try await checkpointGit(["write-tree"], in: folder, environment: environment)
        }
    }

    /// A commit of `tree` on top of HEAD, or without a parent on an unborn branch.
    func snapshotCommit(tree: String, message: String, in folder: URL) async throws -> String {
        var arguments = ["commit-tree", tree, "-m", message]
        if let head = await headCommit(in: folder) { arguments += ["-p", head] }
        return try await checkpointGit(arguments, in: folder, environment: Self.snapshotIdentity)
    }

    /// Runs `body` with an environment whose `GIT_INDEX_FILE` is a copy of the folder's index, so
    /// whatever it stages leaves the user's index alone.
    func withScratchIndex<T>(of folder: URL, _ body: ([String: String]) async throws -> T) async throws -> T {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "archipel-snapshot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let index = scratch.appending(path: "index")
        // Starting from the real index keeps its stat cache, so `add` only reads the files that
        // changed instead of hashing the whole tree. An unborn repository has none, which is fine.
        if let path = try? await run(["rev-parse", "--path-format=absolute", "--git-path", "index"], in: folder) {
            let real = URL(filePath: path.trimmingCharacters(in: .whitespacesAndNewlines))
            try? FileManager.default.copyItem(at: real, to: index)
        }
        return try await body(Self.snapshotIdentity.merging(["GIT_INDEX_FILE": index.path]) { _, new in new })
    }

    /// Clears assume-unchanged and skip-worktree in the scratch index for every marked file that
    /// is on disk. A marked file that is missing keeps its index version, so it comes back rather
    /// than being recorded as deleted, which is what a sparse checkout would otherwise look like.
    func revealHiddenEdits(in folder: URL, environment: [String: String]) async throws {
        let top = URL(filePath: try await run(["rev-parse", "--show-toplevel"], in: folder).trimmingCharacters(in: .newlines), directoryHint: .isDirectory)
        let listed = try await GitProcess.run(["ls-files", "-v", "-z"], in: top, readOnly: true, environment: environment)
        guard listed.status == 0 else { throw GitError(command: "git ls-files", output: listed) }
        var assumed: [String] = []
        var skipped: [String] = []
        for entry in listed.stdout.split(separator: "\0") {
            guard let tag = entry.first, entry.count > 2 else { continue }
            let path = String(entry.dropFirst(2))
            // attributesOfItem does not follow a symlink, so a link to nowhere still counts as there.
            guard (try? FileManager.default.attributesOfItem(atPath: top.appending(path: path).path)) != nil else { continue }
            // ls-files -v writes the tag in lowercase for assume-unchanged and as S for skip-worktree.
            if tag.isLowercase { assumed.append(path) }
            if tag == "S" || tag == "s" { skipped.append(path) }
        }
        // update-index applies only the last of these options it is given, hence one run each.
        for (option, paths) in [("--no-assume-unchanged", assumed), ("--no-skip-worktree", skipped)] {
            for batch in Self.batches(paths) {
                try await checkpointGit(["update-index", option, "--"] + batch, in: top, environment: environment)
            }
        }
    }

    /// Stages everything and commits it on the current branch, returning the commit. With nothing
    /// to commit it returns HEAD as it is, so a task that changed no files still gets a checkpoint.
    public func commitCheckpoint(message: String, in folder: URL) async throws -> String {
        if folder.isRemote { return try await machineCommitCheckpoint(message: message, in: folder) }
        try await stageAll(in: folder)
        let staged = try await GitProcess.run(["diff", "--cached", "--quiet"], in: folder, readOnly: true)
        if staged.status != 0 {
            try await commit(message: message, in: folder)
        }
        guard let head = await headCommit(in: folder) else {
            throw GitError(message: String(localized: "There is nothing to commit yet."))
        }
        return head
    }

    /// The files that differ between two checkpoints, as paths from the repository's root.
    public func changedFiles(from: String, to: String, in folder: URL) async throws -> [String] {
        try await run(["diff", "--name-only", "--no-renames", "-z", from, to, "--"], in: folder, reach: .anyMachine)
            .split(separator: "\0").map(String.init)
    }

    /// Why the working tree is no place to start committing into, or nil when it is clean and at
    /// rest. A run that commits its work stages everything there is, so anything already
    /// uncommitted would go into its first commit, and a commit made in the middle of a merge or
    /// a rebase would conclude or extend that instead. Only throws for a folder on another machine,
    /// when that could not be asked.
    public func obstacleToCommitting(in folder: URL) async throws -> String? {
        if folder.isRemote { return try await machineObstacleToCommitting(in: folder) }
        if let what = await operationInProgress(in: folder, among: Self.operationsBlockingCommits) {
            return String(localized: "The worktree is in the middle of \(what).")
        }
        guard let status = try? await run(["status", "--porcelain=v1"], in: folder) else {
            return String(localized: "The state of the worktree couldn't be read.")
        }
        return status.contains(where: { !$0.isWhitespace }) ? String(localized: "The worktree has changes that aren't committed.") : nil
    }

    /// What git leaves in the git directory while each operation is unfinished, with how to name
    /// it to the user.
    static var operationsBlockingCommits: [(marker: String, name: String)] {
        [
            ("MERGE_HEAD", String(localized: "a merge")),
            ("rebase-merge", String(localized: "a rebase")),
            ("rebase-apply", String(localized: "a rebase")),
            ("CHERRY_PICK_HEAD", String(localized: "a cherry-pick")),
        ]
    }

    /// The name of the first of `operations` that is under way in the folder's worktree, or nil.
    /// `--git-path` resolves to the worktree's own git directory, where these markers live.
    func operationInProgress(in folder: URL, among operations: [(marker: String, name: String)]) async -> String? {
        for (marker, name) in operations {
            guard let path = try? await run(["rev-parse", "--path-format=absolute", "--git-path", marker], in: folder) else { continue }
            if FileManager.default.fileExists(atPath: path.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return name
            }
        }
        return nil
    }

    /// Removes every ref under `prefix`, such as a finished run's snapshots. The commits they kept
    /// alive go with git's next collection.
    public func deleteRefs(under prefix: String, in folder: URL) async throws {
        if folder.isRemote { return try await machineDeleteRefs(under: prefix, in: folder) }
        let listed = try await run(["for-each-ref", "--format=%(refname)", prefix], in: folder)
        for ref in listed.split(whereSeparator: \.isNewline) {
            try await run(["update-ref", "-d", String(ref)], in: folder, readOnly: false)
        }
    }

    /// A snapshot is the app's own bookkeeping, so it must not depend on the user having set a
    /// name and email, and must not be signed with their key.
    static let snapshotIdentity = [
        "GIT_AUTHOR_NAME": "Archipel",
        "GIT_AUTHOR_EMAIL": "archipel@localhost",
        "GIT_COMMITTER_NAME": "Archipel",
        "GIT_COMMITTER_EMAIL": "archipel@localhost",
    ]

    /// Config for a scan that must not miss a file: nothing a cache remembers is believed.
    /// Passed through the environment so it reaches git without crowding the command line.
    static let uncachedScan = [
        "GIT_CONFIG_COUNT": "2",
        "GIT_CONFIG_KEY_0": "core.fsmonitor",
        "GIT_CONFIG_VALUE_0": "false",
        "GIT_CONFIG_KEY_1": "core.untrackedCache",
        "GIT_CONFIG_VALUE_1": "false",
    ]

    @discardableResult
    func checkpointGit(_ arguments: [String], in folder: URL, environment: [String: String]) async throws -> String {
        let result = try await GitProcess.run(arguments, in: folder, readOnly: false, environment: environment)
        guard result.status == 0 else {
            throw GitError(command: "git \(arguments.first ?? "")", output: result)
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
