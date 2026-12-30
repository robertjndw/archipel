import Foundation
import RemoteFolderKit

/// What `saveForArchive` kept of a worktree before its folder is deleted.
public struct GitArchiveRecord: Equatable, Sendable {
    /// The commit the worktree had checked out.
    public var head: String
    /// The commit holding the uncommitted and untracked files, or nil when there were none.
    public var snapshot: String?

    public init(head: String, snapshot: String?) {
        self.head = head
        self.snapshot = snapshot
    }
}

/// How `restoreFromArchive` brought a worktree back.
public enum GitArchiveRestoration: Equatable, Sendable {
    /// The worktree is as it was archived, and the archive ref is gone.
    case restored
    /// The worktree is back, but its branch has moved on since, so the saved changes were not put
    /// on top of commits they were never made against. `commit` holds them, and the archive ref
    /// still keeps it alive.
    case changesKept(commit: String)
}

/// Archiving deletes a worktree's folder and brings it back later. Everything git would not
/// otherwise keep, the uncommitted and untracked files, goes into a commit that a ref of the app's
/// own holds on to. Ignored files are not kept.
///
/// The folder is deleted with `git worktree remove --force` right after `saveForArchive`, so
/// anything the snapshot misses is lost. That is why `archiveObstacle` refuses every state a
/// snapshot cannot hold, and why restoring checks the files before it lets go of the ref.
extension GitClient {
    /// Under `refs/archipel` like the run checkpoints, so git never collects the commits and no
    /// branch list shows them. It also outlives the branch, which may be deleted after a merge.
    public static func archiveRef(_ id: UUID) -> String {
        "refs/archipel/archive/\(id.uuidString.lowercased())"
    }

    /// Where a commit goes that an archive ref held when the same worktree was archived again.
    /// Named after the commit, which is what the user was given to find it by.
    static func keptRef(_ commit: String) -> String {
        "refs/archipel/kept/\(commit)"
    }

    /// Why the worktree cannot be archived, as a sentence for the user, or nil when it can.
    public func archiveObstacle(in folder: URL) async -> String? {
        let unreadable = String(localized: "The state of the worktree couldn't be read.")
        guard let output = try? await run(["rev-parse", "--show-toplevel"], in: folder) else { return unreadable }
        let top = URL(filePath: output.trimmingCharacters(in: .newlines), directoryHint: .isDirectory)

        // Asked first because nothing else would stop for it: git only refuses a locked worktree when
        // its folder is about to go, after its sessions have ended.
        guard let entries = try? await worktrees(of: top) else { return unreadable }
        let target = Self.resolvedPath(top)
        if let entry = entries.first(where: { Self.resolvedPath($0.path) == target }), entry.isLocked {
            return Self.lockedMessage(reason: entry.lockReason)
        }
        // A snapshot holds files, not the half-finished operation around them, so the restored
        // worktree would have lost track of what it was doing.
        if let what = await operationInProgress(in: top, among: Self.operationsBlockingArchive) {
            return String(localized: "The worktree is in the middle of \(what).")
        }
        guard await headCommit(in: top) != nil else {
            return String(localized: "The worktree has no commit yet.")
        }
        // A restored worktree is a full checkout, so a sparse one would not come back as it was.
        guard let sparse = try? await GitProcess.run(["config", "--type=bool", "--get", "core.sparseCheckout"], in: top, readOnly: true) else {
            return unreadable
        }
        if sparse.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true" {
            return String(localized: "The worktree uses a sparse checkout, which archiving can't bring back.")
        }

        // A snapshot records a submodule or a nested repository as the commit it is at, not as
        // its files, so its uncommitted work and even its commits would be deleted with the folder.
        guard let submodules = try? await submodulePaths(in: top) else { return unreadable }
        // An uninitialized submodule is an empty folder, which loses nothing.
        if let path = submodules.first(where: { Self.isPopulatedDirectory(top.appending(path: $0)) }) {
            return String(localized: "The submodule \(path) has files checked out, which archiving would delete.")
        }
        // Listing untracked files one by one stops at a nested repository and names its folder,
        // with a trailing slash, so those are the only entries that end in one. Nested
        // repositories in ignored folders are not listed, and need not be: ignored files go anyway.
        guard let untracked = try? await run(["ls-files", "--others", "--exclude-standard", "-z"], in: top) else { return unreadable }
        if let nested = untracked.split(separator: "\0").first(where: { $0.hasSuffix("/") }) {
            return String(localized: "\(String(nested.dropLast())) is a repository of its own, which archiving would delete.")
        }
        return nil
    }

    /// Records the worktree in the archive ref and returns what it recorded. The ref exists when
    /// this returns, so the folder can then be deleted.
    public func saveForArchive(id: UUID, in folder: URL) async throws -> GitArchiveRecord {
        // Again here, because agents may have been at work between the caller's check and now.
        if let obstacle = await archiveObstacle(in: folder) {
            throw GitError(message: obstacle)
        }
        guard let head = await headCommit(in: folder) else {
            throw GitError(message: String(localized: "The worktree has no commit yet."))
        }
        // Built even when status reads clean: status trusts the assume-unchanged and skip-worktree
        // marks, and the thorough snapshot does not. Comparing trees is what decides.
        let tree = try await snapshotTree(in: folder, thorough: true)
        if let nested = try await populatedGitlink(in: tree, folder: folder) {
            throw GitError(message: String(localized: "\(nested) is a repository of its own, which archiving would delete."))
        }
        let headTree = try await run(["rev-parse", "--verify", "\(head)^{tree}"], in: folder).trimmingCharacters(in: .whitespacesAndNewlines)
        let snapshot = tree == headTree ? nil : try await snapshotCommit(tree: tree, message: "Archived by Archipel", in: folder)
        let target = snapshot ?? head
        let ref = Self.archiveRef(id)
        // An earlier archive of this worktree can have left changes here that were never put back,
        // and this ref may be all that holds them. They move aside instead of being overwritten.
        if let earlier = await resolvedCommit(ref, in: folder), earlier != target, await !isAncestor(earlier, of: target, in: folder) {
            try await run(["update-ref", Self.keptRef(earlier), earlier], in: folder, readOnly: false)
        }
        try await run(["update-ref", ref, target], in: folder, readOnly: false)
        guard await resolvedCommit(ref, in: folder) == target else {
            throw GitError(message: String(localized: "The archive couldn't be recorded in the repository."))
        }
        return GitArchiveRecord(head: head, snapshot: snapshot)
    }

    /// Brings an archived worktree back at `path`. `branch` is nil for a worktree that was on a
    /// detached HEAD; `head` and `snapshot` are what `saveForArchive` returned.
    ///
    /// A failure leaves the repository as it found it, archive ref included, so the same call can
    /// be tried again.
    public func restoreFromArchive(
        id: UUID, repository: URL, path: URL, branch: String?, head: String, snapshot: String?
    ) async throws -> GitArchiveRestoration {
        try repository.requireLocal()
        try path.requireLocal()
        let target = Self.resolvedPath(path)
        let entries = try await worktrees(of: repository)
        let registered = entries.first { Self.resolvedPath($0.path) == target }

        if let registered, !registered.isPrunable {
            // The app quit after saving but before the folder was deleted, so the work is still in
            // it. The ref goes only if the folder really holds what was saved; a folder that git
            // started deleting may have lost part of it.
            guard await worktreeHolds(snapshot ?? head, in: path) else {
                return .changesKept(commit: snapshot ?? head)
            }
            try? await deleteArchiveRef(id: id, in: repository)
            return .restored
        }
        if Self.itemExists(at: path) {
            throw GitError(message: String(localized: "\(path.path) already exists."))
        }

        for commit in [head, snapshot].compactMap(\.self) where await resolvedCommit(commit, in: repository) == nil {
            throw GitError(message: String(localized: "The archived commits are no longer in the repository."))
        }

        var arguments = ["worktree", "add"]
        var createdBranch: String?
        var applies = snapshot != nil
        var kept: String?
        if let branch {
            if let other = entries.first(where: { $0.branch == branch && Self.resolvedPath($0.path) != target }) {
                throw GitError(message: String(localized: "The branch \(branch) is checked out at \(other.path.path). Switch that worktree to another branch first."))
            }
            if let tip = await resolvedCommit("refs/heads/\(branch)", in: repository) {
                arguments += ["--", path.path, branch]
                if tip != head {
                    applies = false
                    // Without changes there is nothing to keep, unless the branch was rewritten
                    // and the old commits now hang on the ref alone.
                    if let snapshot {
                        kept = snapshot
                    } else if await !isAncestor(head, of: tip, in: repository) {
                        kept = head
                    }
                }
            } else {
                arguments += ["-b", branch, "--", path.path, head]
                createdBranch = branch
            }
        } else {
            arguments += ["--detach", "--", path.path, head]
        }

        // Git still lists a worktree whose folder was deleted by hand, and refuses the path and its
        // branch until that entry is gone. A locked one stays, and git says so.
        if let registered {
            try await run(["worktree", "remove", "--", registered.path.path], in: repository, readOnly: false)
        }

        let added = try await GitProcess.run(arguments, in: repository, readOnly: false)
        if added.status != 0 {
            // A failing post-checkout hook fails the command after the worktree is complete; that
            // one is kept, as `addWorktree` does.
            let entry = (try? await worktrees(of: repository))?.first { Self.resolvedPath($0.path) == target && !$0.isPrunable }
            let complete = if let entry {
                if let branch { entry.branch == branch } else { await headCommit(in: path) == head }
            } else {
                false
            }
            guard complete else {
                await discardRestoredWorktree(at: path, repository: repository, createdBranch: createdBranch)
                throw GitError(worktreeAddFailure: added)
            }
        }

        if applies, let snapshot {
            do {
                // restore runs post-checkout too, and fails with the hook after the files are
                // written. The hook already ran for the checkout above, and the files are about to
                // be compared with the snapshot, which is the check that matters.
                var modes = ["--no-overlay"]
                // Where the file system ignores case, the first pass can write a file renamed only
                // in case and then delete it again under its old name. The second only writes. It
                // fails on a snapshot without files, which has nothing to write.
                if try await !run(["ls-tree", "--name-only", snapshot], in: path).isEmpty { modes.append("--overlay") }
                for mode in modes {
                    let restored = try await GitProcess.run(
                        ["restore", mode, "--source=\(snapshot)", "--worktree", "--", "."], in: path, readOnly: false,
                        environment: ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "core.hooksPath", "GIT_CONFIG_VALUE_0": "/dev/null"]
                    )
                    guard restored.status == 0 else { throw GitError(command: "git restore", output: restored) }
                }
                // restore only warns when it cannot remove a file, and exits 0.
                guard await worktreeHolds(snapshot, in: path) else {
                    throw GitError(message: String(localized: "The archived changes couldn't all be put back."))
                }
            } catch {
                await discardRestoredWorktree(at: path, repository: repository, createdBranch: createdBranch)
                throw error
            }
        }

        if let kept { return .changesKept(commit: kept) }
        // The worktree is back whatever happens here. A ref that stays only keeps commits alive,
        // and failing now would tell the caller the restore did not happen.
        try? await deleteArchiveRef(id: id, in: repository)
        return .restored
    }

    /// Drops the archive ref. The commits it held go with git's next collection, unless a branch
    /// still has them. A ref that is already gone is fine.
    public func deleteArchiveRef(id: UUID, in repository: URL) async throws {
        try await run(["update-ref", "-d", Self.archiveRef(id)], in: repository, readOnly: false)
    }

    static var operationsBlockingArchive: [(marker: String, name: String)] {
        operationsBlockingCommits + [
            ("REVERT_HEAD", String(localized: "a revert")),
            // Left behind by a cherry-pick or revert of several commits until it is continued.
            ("sequencer", String(localized: "a cherry-pick or revert")),
            ("BISECT_LOG", String(localized: "a bisect")),
        ]
    }

    /// Whether the files in `folder` are exactly what `commit` holds, for every path it holds.
    /// Other files, such as ones a post-checkout hook generated, do not count against it.
    ///
    /// Everything happens in a scratch index that starts from the folder's own: `add -u` reads the
    /// tracked files, and the paths only `commit` has are added by name, ignored or not, since an
    /// ignored file can be in it when the user force-added it. The tree that results equals the commit's
    /// only if every one of its files is on disk as it was.
    func worktreeHolds(_ commit: String, in folder: URL) async -> Bool {
        do {
            let expected = try await run(["rev-parse", "--verify", "\(commit)^{tree}"], in: folder).trimmingCharacters(in: .whitespacesAndNewlines)
            let top = URL(filePath: try await run(["rev-parse", "--show-toplevel"], in: folder).trimmingCharacters(in: .newlines), directoryHint: .isDirectory)
            let actual = try await withScratchIndex(of: top) { scratch in
                let environment = scratch.merging(Self.uncachedScan) { _, new in new }
                // Not through checkpointGit, whose trimming would eat a leading space of the first name.
                let indexed = try await GitProcess.run(["ls-files", "-z"], in: top, readOnly: true, environment: environment)
                guard indexed.status == 0 else { throw GitError(command: "git ls-files", output: indexed) }
                let wanted = try await run(["ls-tree", "-r", "-z", "--name-only", commit], in: top)
                let wantedPaths = Set(wanted.split(separator: "\0"))
                let indexedPaths = Set(indexed.stdout.split(separator: "\0"))
                let missing = wantedPaths.subtracting(indexedPaths)
                // Where the file system ignores case, the old name of a file renamed only in case
                // still finds the file, and would count as a second one.
                let folded = Set(missing.map { $0.lowercased() })
                let renamed = indexedPaths.subtracting(wantedPaths).filter { folded.contains($0.lowercased()) }
                for batch in Self.batches(renamed.map(String.init)) {
                    try await checkpointGit(["update-index", "--force-remove", "--"] + batch, in: top, environment: environment)
                }
                // A half-archived folder still has the user's marks, which the snapshot looked past.
                try await revealHiddenEdits(in: top, environment: scratch)
                try await checkpointGit(["add", "-u"], in: top, environment: environment)
                // Not `git add`, which would fold a name into one that differs only in case.
                for batch in Self.batches(missing.map(String.init)) {
                    try await checkpointGit(["update-index", "--add", "--"] + batch, in: top, environment: environment)
                }
                return try await checkpointGit(["write-tree"], in: top, environment: environment)
            }
            return actual == expected
        } catch {
            return false
        }
    }

    /// The first gitlink in `tree` whose folder has files in it, which `add -A` records for a
    /// nested repository it finds.
    private func populatedGitlink(in tree: String, folder: URL) async throws -> String? {
        let top = URL(filePath: try await run(["rev-parse", "--show-toplevel"], in: folder).trimmingCharacters(in: .newlines), directoryHint: .isDirectory)
        let listed = try await run(["ls-tree", "-r", "-z", tree], in: top)
        for entry in listed.split(separator: "\0") where entry.hasPrefix("160000 ") {
            guard let tab = entry.firstIndex(of: "\t") else { continue }
            let path = String(entry[entry.index(after: tab)...])
            if Self.isPopulatedDirectory(top.appending(path: path)) { return path }
        }
        return nil
    }

    /// Takes back a worktree this restore added. The folder was not there before, so deleting
    /// what is left of it can only delete what the restore wrote.
    private func discardRestoredWorktree(at path: URL, repository: URL, createdBranch: String?) async {
        _ = try? await GitProcess.run(["worktree", "remove", "--force", "--", path.path], in: repository, readOnly: false)
        if Self.itemExists(at: path) {
            try? FileManager.default.removeItem(at: path)
            _ = try? await GitProcess.run(["worktree", "remove", "--", path.path], in: repository, readOnly: false)
        }
        if let createdBranch {
            _ = try? await GitProcess.run(["branch", "-D", "--", createdBranch], in: repository, readOnly: false)
        }
    }

    private func resolvedCommit(_ revision: String, in folder: URL) async -> String? {
        guard let output = try? await run(["rev-parse", "--verify", "--quiet", "\(revision)^{commit}"], in: folder) else { return nil }
        let sha = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return sha.isEmpty ? nil : sha
    }

    private func isAncestor(_ commit: String, of descendant: String, in folder: URL) async -> Bool {
        let result = try? await GitProcess.run(["merge-base", "--is-ancestor", commit, descendant], in: folder, readOnly: true)
        return result?.status == 0
    }

    /// Like `canonicalPath`, but a path that does not exist yet is resolved through its nearest
    /// existing parent, so `/var/x/gone` still matches the `/private/var/x/gone` git lists for a
    /// worktree whose folder was deleted.
    static func resolvedPath(_ url: URL) -> String {
        var existing = url.standardizedFileURL
        var rest: [String] = []
        while existing.path != "/" {
            if let resolved = realpath(existing.path, nil) {
                defer { free(resolved) }
                return rest.reversed().reduce(URL(filePath: String(cString: resolved))) { $0.appending(path: $1) }.path
            }
            rest.append(existing.lastPathComponent)
            existing = existing.deletingLastPathComponent()
        }
        return url.standardizedFileURL.path
    }

    /// Whether anything is at `url`, a symlink to nowhere included.
    static func itemExists(at url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    /// A real folder, not a symlink to one, with anything at all in it.
    static func isPopulatedDirectory(_ url: URL) -> Bool {
        guard let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType,
              type == .typeDirectory
        else { return false }
        return !((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).isEmpty
    }
}
