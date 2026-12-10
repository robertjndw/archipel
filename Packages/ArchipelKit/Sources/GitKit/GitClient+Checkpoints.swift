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
        guard let output = try? await run(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], in: folder) else { return nil }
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
        let environment = Self.snapshotIdentity.merging(["GIT_INDEX_FILE": index.path]) { _, new in new }

        try await checkpointGit(["add", "-A"], in: folder, environment: environment)
        let tree = try await checkpointGit(["write-tree"], in: folder, environment: environment)
        var arguments = ["commit-tree", tree, "-m", message]
        if let head = await headCommit(in: folder) { arguments += ["-p", head] }
        let commit = try await checkpointGit(arguments, in: folder, environment: environment)
        try await run(["update-ref", ref, commit], in: folder, readOnly: false)
        return commit
    }

    /// Stages everything and commits it on the current branch, returning the commit. With nothing
    /// to commit it returns HEAD as it is, so a task that changed no files still gets a checkpoint.
    public func commitCheckpoint(message: String, in folder: URL) async throws -> String {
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

    /// Why the working tree is no place to start committing into, or nil when it is clean and at
    /// rest. A run that commits its work stages everything there is, so anything already
    /// uncommitted would go into its first commit, and a commit made in the middle of a merge or
    /// a rebase would conclude or extend that instead.
    public func obstacleToCommitting(in folder: URL) async -> String? {
        for (marker, what) in [("MERGE_HEAD", String(localized: "a merge")), ("rebase-merge", String(localized: "a rebase")), ("rebase-apply", String(localized: "a rebase")), ("CHERRY_PICK_HEAD", String(localized: "a cherry-pick"))] {
            guard let path = try? await run(["rev-parse", "--path-format=absolute", "--git-path", marker], in: folder) else { continue }
            if FileManager.default.fileExists(atPath: path.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return String(localized: "The worktree is in the middle of \(what).")
            }
        }
        guard let status = try? await run(["status", "--porcelain=v1"], in: folder) else {
            return String(localized: "The state of the worktree couldn't be read.")
        }
        return status.contains(where: { !$0.isWhitespace }) ? String(localized: "The worktree has changes that aren't committed.") : nil
    }

    /// Removes every ref under `prefix`, such as a finished run's snapshots. The commits they kept
    /// alive go with git's next collection.
    public func deleteRefs(under prefix: String, in folder: URL) async throws {
        let listed = try await run(["for-each-ref", "--format=%(refname)", prefix], in: folder)
        for ref in listed.split(whereSeparator: \.isNewline) {
            try await run(["update-ref", "-d", String(ref)], in: folder, readOnly: false)
        }
    }

    /// A snapshot is the app's own bookkeeping, so it must not depend on the user having set a
    /// name and email, and must not be signed with their key.
    private static let snapshotIdentity = [
        "GIT_AUTHOR_NAME": "Archipel",
        "GIT_AUTHOR_EMAIL": "archipel@localhost",
        "GIT_COMMITTER_NAME": "Archipel",
        "GIT_COMMITTER_EMAIL": "archipel@localhost",
    ]

    @discardableResult
    private func checkpointGit(_ arguments: [String], in folder: URL, environment: [String: String]) async throws -> String {
        let result = try await GitProcess.run(arguments, in: folder, readOnly: false, environment: environment)
        guard result.status == 0 else {
            throw GitError(command: "git \(arguments.first ?? "")", output: result)
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
