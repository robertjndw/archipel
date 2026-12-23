import Foundation
import Testing
import TestSupport
@testable import GitKit

/// Archiving deletes a worktree's folder after saving it to a ref, so these run the whole trip on
/// real repositories: save, delete the folder the way the app does, restore, and look at the files.
/// Each test gets a repository with a linked worktree on `feature`, removed in deinit.
final class GitArchiveTests {
    let base: URL
    /// `base` as the temporary directory spells it, `/var/...` where git says `/private/var/...`.
    let unresolvedBase: URL
    let repo: URL
    let worktree: URL
    let client = GitClient()
    let id = UUID()
    var ref: String { GitClient.archiveRef(id) }

    init() async throws {
        let name = "GitArchiveTests-\(UUID().uuidString)"
        let temp = realpath(FileManager.default.temporaryDirectory.path, nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
        base = URL(filePath: temp).appending(path: name)
        unresolvedBase = FileManager.default.temporaryDirectory.appending(path: name)
        repo = base.appending(path: "repo")
        worktree = base.appending(path: "feature")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await git(repo, "init", "-q", "-b", "main")
        try await git(repo, "config", "user.name", "Tests")
        try await git(repo, "config", "user.email", "tests@example.invalid")
        try await git(repo, "config", "commit.gpgsign", "false")
        try await git(repo, "config", "core.autocrlf", "false")
        try await git(repo, "config", "core.hooksPath", "/dev/null")
        try write(repo, "tracked.txt", "one\n")
        try write(repo, "other.txt", "other\n")
        try write(repo, ".gitignore", "*.log\nbuild/\n")
        try await git(repo, "add", "-A")
        try await git(repo, "commit", "-q", "-m", "first")
        try await git(repo, "worktree", "add", "-q", "-b", "feature", worktree.path)
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: Saving

    @Test func theRefNamesTheWorktreeInLowercase() {
        let id = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
        #expect(GitClient.archiveRef(id) == "refs/archipel/archive/6f9619ff-8b86-d011-b42d-00c04fc964ff")
    }

    @Test func aCleanWorktreeIsSavedAsItsHead() async throws {
        let head = try await git(worktree, "rev-parse", "HEAD")

        let record = try await client.saveForArchive(id: id, in: worktree)

        #expect(record == GitArchiveRecord(head: head, snapshot: nil))
        #expect(try await git(repo, "rev-parse", ref) == head)
    }

    @Test func aDirtyWorktreeIsSavedAsASnapshotOnItsHead() async throws {
        try write(worktree, "tracked.txt", "two\n")
        try write(worktree, "untracked.txt", "new\n")
        try write(worktree, "staged.txt", "staged\n")
        try write(worktree, "noise.log", "ignored\n")
        try await git(worktree, "add", "staged.txt")
        let head = try await git(worktree, "rev-parse", "HEAD")
        let statusBefore = try await git(worktree, "status", "--porcelain=v1")

        let record = try await client.saveForArchive(id: id, in: worktree)

        let snapshot = try #require(record.snapshot)
        #expect(record.head == head)
        #expect(try await git(repo, "rev-parse", ref) == snapshot)
        #expect(try await git(repo, "rev-parse", "\(snapshot)^") == head)
        #expect(try await git(repo, "show", "\(snapshot):tracked.txt") == "two")
        #expect(try await git(repo, "show", "\(snapshot):untracked.txt") == "new")
        #expect(try await git(repo, "show", "\(snapshot):staged.txt") == "staged")
        #expect(!(try await git(repo, "ls-tree", "-r", "--name-only", snapshot)).contains("noise.log"))
        #expect(try await git(worktree, "status", "--porcelain=v1") == statusBefore)
        #expect(try await git(worktree, "rev-parse", "HEAD") == head)
    }

    /// Status trusts these marks and reads the tree as clean, which is how the edits would be lost.
    @Test func editsHiddenByAssumeUnchangedOrSkipWorktreeAreSaved() async throws {
        try await git(worktree, "update-index", "--assume-unchanged", "tracked.txt")
        try await git(worktree, "update-index", "--skip-worktree", "other.txt")
        try write(worktree, "tracked.txt", "hidden edit\n")
        try write(worktree, "other.txt", "skipped edit\n")
        #expect(try await git(worktree, "status", "--porcelain=v1") == "")

        let record = try await client.saveForArchive(id: id, in: worktree)

        let snapshot = try #require(record.snapshot)
        #expect(try await git(repo, "show", "\(snapshot):tracked.txt") == "hidden edit")
        #expect(try await git(repo, "show", "\(snapshot):other.txt") == "skipped edit")
        // The marks in the user's own index are untouched.
        #expect(try await git(worktree, "ls-files", "-v", "tracked.txt", "other.txt") == "S other.txt\nh tracked.txt")
    }

    @Test func savingRefusesAnObstacleAndRecordsNothing() async throws {
        try await git(repo, "init", "-q", worktree.appending(path: "nested").path)
        try write(worktree.appending(path: "nested"), "inner.txt", "inner\n")

        await #expect(throws: GitError.self) {
            _ = try await client.saveForArchive(id: id, in: worktree)
        }
        #expect(try await git(repo, "for-each-ref", "refs/archipel") == "")
    }

    // MARK: Obstacles

    @Test func aCleanOrDirtyWorktreeAtRestHasNoObstacle() async throws {
        #expect(await client.archiveObstacle(in: worktree) == nil)
        try write(worktree, "tracked.txt", "two\n")
        try write(worktree, "untracked.txt", "new\n")
        #expect(await client.archiveObstacle(in: worktree) == nil)
    }

    @Test(arguments: [
        ("MERGE_HEAD", false, "merge"),
        ("rebase-merge", true, "rebase"),
        ("rebase-apply", true, "rebase"),
        ("CHERRY_PICK_HEAD", false, "cherry-pick"),
        ("REVERT_HEAD", false, "revert"),
        ("sequencer", true, "cherry-pick or revert"),
        ("BISECT_LOG", false, "bisect"),
    ])
    func anUnfinishedOperationIsAnObstacle(marker: String, isFolder: Bool, name: String) async throws {
        let path = URL(filePath: try await git(worktree, "rev-parse", "--path-format=absolute", "--git-path", marker))
        if isFolder {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        } else {
            try (try await git(worktree, "rev-parse", "HEAD") + "\n").write(to: path, atomically: true, encoding: .utf8)
        }
        #expect(await client.archiveObstacle(in: worktree) == "The worktree is in the middle of a \(name).")
        // The main checkout has a git directory of its own and is not in the middle of anything.
        #expect(await client.archiveObstacle(in: repo) == nil)
    }

    /// Committing still only minds the four it always did.
    @Test func aRevertOrBisectIsNoObstacleToCommitting() async throws {
        let head = try await git(worktree, "rev-parse", "HEAD")
        for marker in ["REVERT_HEAD", "BISECT_LOG"] {
            let path = try await git(worktree, "rev-parse", "--path-format=absolute", "--git-path", marker)
            try (head + "\n").write(to: URL(filePath: path), atomically: true, encoding: .utf8)
        }
        #expect(try await client.obstacleToCommitting(in: worktree) == nil)
    }

    @Test func aRepositoryWithoutACommitIsAnObstacle() async throws {
        let empty = base.appending(path: "empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try await git(empty, "init", "-q", "-b", "main")
        try write(empty, "a.txt", "a\n")
        #expect(await client.archiveObstacle(in: empty) == "The worktree has no commit yet.")
    }

    @Test func aFolderOutsideAnyRepositoryCannotBeRead() async throws {
        let plain = base.appending(path: "plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        #expect(await client.archiveObstacle(in: plain) == "The state of the worktree couldn't be read.")
        #expect(await client.archiveObstacle(in: base.appending(path: "missing")) == "The state of the worktree couldn't be read.")
    }

    @Test func aNestedRepositoryIsAnObstacleWithOrWithoutACommit() async throws {
        let nested = worktree.appending(path: "tools/nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try await git(nested, "init", "-q", "-b", "main")
        try write(nested, "inner.txt", "inner\n")
        #expect(await client.archiveObstacle(in: worktree) == "tools/nested is a repository of its own, which archiving would delete.")

        try await git(nested, "-c", "user.name=T", "-c", "user.email=t@example.invalid", "add", "-A")
        try await git(nested, "-c", "user.name=T", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "inner")
        #expect(await client.archiveObstacle(in: worktree) == "tools/nested is a repository of its own, which archiving would delete.")
    }

    @Test func aNestedRepositoryInAnIgnoredFolderIsNoObstacle() async throws {
        let nested = worktree.appending(path: "build/cache")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try await git(nested, "init", "-q", "-b", "main")
        try write(nested, "inner.txt", "inner\n")
        #expect(await client.archiveObstacle(in: worktree) == nil)
    }

    @Test func aCheckedOutSubmoduleIsAnObstacleAndAnUninitializedOneIsNot() async throws {
        let library = base.appending(path: "library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try await git(library, "init", "-q", "-b", "main")
        try write(library, "lib.txt", "lib\n")
        try await git(library, "-c", "user.name=T", "-c", "user.email=t@example.invalid", "add", "-A")
        try await git(library, "-c", "user.name=T", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "lib")
        try await git(repo, "-c", "protocol.file.allow=always", "submodule", "add", "-q", library.path, "lib")
        try await git(repo, "commit", "-q", "-m", "submodule")
        let second = base.appending(path: "second")
        try await git(repo, "worktree", "add", "-q", "-b", "second", second.path)

        #expect(await client.archiveObstacle(in: repo) == "The submodule lib has files checked out, which archiving would delete.")
        #expect(FileManager.default.fileExists(atPath: second.appending(path: "lib").path))
        #expect(await client.archiveObstacle(in: second) == nil)
    }

    @Test func aSparseCheckoutIsAnObstacle() async throws {
        try await git(worktree, "sparse-checkout", "set", "--no-cone", "tracked.txt")
        #expect(await client.archiveObstacle(in: worktree) == "The worktree uses a sparse checkout, which archiving can't bring back.")
    }

    // MARK: Restoring, by the state of the branch

    @Test func anUnchangedBranchComesBackCleanAndTheRefGoes() async throws {
        let record = try await archive()

        let outcome = try await restore(record)

        #expect(outcome == .restored)
        #expect(try await git(worktree, "branch", "--show-current") == "feature")
        #expect(try await git(worktree, "status", "--porcelain=v1") == "")
        #expect(try read(worktree, "tracked.txt") == "one\n")
        #expect(try await git(repo, "for-each-ref", "refs/archipel") == "")
    }

    @Test func anUnchangedBranchGetsItsChangesBackUnstaged() async throws {
        try write(worktree, "tracked.txt", "two\n")
        try FileManager.default.removeItem(at: worktree.appending(path: "other.txt"))
        try write(worktree, "untracked.txt", "new\n")
        try write(worktree, "staged.txt", "staged\n")
        try await git(worktree, "add", "staged.txt")
        try write(worktree, "noise.log", "ignored\n")
        let record = try await archive()

        let outcome = try await restore(record)

        #expect(outcome == .restored)
        #expect(try await git(worktree, "rev-parse", "HEAD") == record.head)
        #expect(try read(worktree, "tracked.txt") == "two\n")
        #expect(!FileManager.default.fileExists(atPath: worktree.appending(path: "other.txt").path))
        #expect(try read(worktree, "untracked.txt") == "new\n")
        #expect(try read(worktree, "staged.txt") == "staged\n")
        // Ignored files go with the folder, and what was staged is not remembered.
        #expect(!FileManager.default.fileExists(atPath: worktree.appending(path: "noise.log").path))
        let status = Set(try await git(worktree, "status", "--porcelain=v1", "-uall").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
        #expect(status == ["M tracked.txt", "D other.txt", "?? staged.txt", "?? untracked.txt"])
        #expect(try await git(repo, "for-each-ref", "refs/archipel") == "")
    }

    @Test func aBranchWithNewCommitsKeepsTheChangesInTheRef() async throws {
        try write(worktree, "tracked.txt", "mine\n")
        let record = try await archive()
        let snapshot = try #require(record.snapshot)
        try await git(repo, "switch", "-q", "feature")
        try write(repo, "later.txt", "later\n")
        try await git(repo, "add", "-A")
        try await git(repo, "commit", "-q", "-m", "later")
        let tip = try await git(repo, "rev-parse", "HEAD")
        try await git(repo, "switch", "-q", "main")

        let outcome = try await restore(record)

        #expect(outcome == .changesKept(commit: snapshot))
        #expect(try await git(worktree, "rev-parse", "HEAD") == tip)
        #expect(try await git(worktree, "status", "--porcelain=v1") == "")
        #expect(try read(worktree, "tracked.txt") == "one\n")
        #expect(try await git(repo, "rev-parse", ref) == snapshot)
    }

    @Test func archivingAgainDoesNotOverwriteChangesThatWereNeverPutBack() async throws {
        try write(worktree, "tracked.txt", "mine\n")
        let record = try await archive()
        let snapshot = try #require(record.snapshot)
        try await git(repo, "switch", "-q", "feature")
        try await git(repo, "commit", "-q", "--allow-empty", "-m", "later")
        try await git(repo, "switch", "-q", "main")
        #expect(try await restore(record) == .changesKept(commit: snapshot))

        let second = try await archive()

        #expect(second.snapshot == nil)
        #expect(try await git(repo, "rev-parse", ref) == second.head)
        #expect(try await git(repo, "rev-parse", GitClient.keptRef(snapshot)) == snapshot)
    }

    @Test func aCleanWorktreeWhoseBranchMovedOnIsRestored() async throws {
        let record = try await archive()
        try await git(repo, "switch", "-q", "feature")
        try await git(repo, "commit", "-q", "--allow-empty", "-m", "later")
        try await git(repo, "switch", "-q", "main")

        #expect(try await restore(record) == .restored)
        #expect(try await git(repo, "for-each-ref", "refs/archipel") == "")
    }

    /// After a force push or a rebase the old commits may be held by nothing but the ref.
    @Test func aCleanWorktreeWhoseBranchWasRewrittenKeepsTheRef() async throws {
        try write(worktree, "feature.txt", "feature\n")
        try await git(worktree, "add", "-A")
        try await git(worktree, "commit", "-q", "-m", "feature work")
        let record = try await archive()
        try await git(repo, "branch", "-f", "feature", "main")

        #expect(try await restore(record) == .changesKept(commit: record.head))
        #expect(try await git(repo, "rev-parse", ref) == record.head)
    }

    @Test func aDeletedBranchIsRecreatedAtTheSavedCommitWithTheChanges() async throws {
        try write(worktree, "feature.txt", "feature\n")
        try await git(worktree, "add", "-A")
        try await git(worktree, "commit", "-q", "-m", "feature work")
        try write(worktree, "tracked.txt", "mine\n")
        let record = try await archive()
        try await git(repo, "branch", "-D", "feature")

        #expect(try await restore(record) == .restored)
        #expect(try await git(repo, "rev-parse", "refs/heads/feature") == record.head)
        #expect(try await git(worktree, "branch", "--show-current") == "feature")
        #expect(try read(worktree, "tracked.txt") == "mine\n")
        #expect(try read(worktree, "feature.txt") == "feature\n")
        #expect(try await git(repo, "for-each-ref", "refs/archipel") == "")
    }

    @Test func aBranchCheckedOutElsewhereIsRefusedWithWhere() async throws {
        try write(worktree, "tracked.txt", "mine\n")
        let record = try await archive()
        let elsewhere = base.appending(path: "elsewhere")
        try await git(repo, "worktree", "add", "-q", elsewhere.path, "feature")

        let error = await #expect(throws: GitError.self) { _ = try await self.restore(record) }

        #expect(error?.message.contains("feature") == true)
        #expect(error?.message.contains(elsewhere.path) == true)
        #expect(!FileManager.default.fileExists(atPath: worktree.path))
        #expect(try await git(repo, "rev-parse", ref) == record.snapshot)
    }

    @Test func aDetachedWorktreeComesBackDetachedWithItsChanges() async throws {
        try await git(worktree, "switch", "-q", "--detach")
        try write(worktree, "tracked.txt", "detached\n")
        let record = try await archive()

        let outcome = try await client.restoreFromArchive(
            id: id, repository: repo, path: worktree, branch: nil, head: record.head, snapshot: record.snapshot
        )

        #expect(outcome == .restored)
        #expect(try await git(worktree, "branch", "--show-current") == "")
        #expect(try await git(worktree, "rev-parse", "HEAD") == record.head)
        #expect(try read(worktree, "tracked.txt") == "detached\n")
        #expect(try await git(repo, "for-each-ref", "refs/archipel") == "")
    }

    // MARK: Restoring, by what changed

    @Test func everyFileDeletedComesBackDeleted() async throws {
        for name in ["tracked.txt", "other.txt", ".gitignore"] {
            try FileManager.default.removeItem(at: worktree.appending(path: name))
        }
        let record = try await archive()
        #expect(try await git(repo, "ls-tree", "-r", try #require(record.snapshot)) == "")

        #expect(try await restore(record) == .restored)
        #expect(try FileManager.default.contentsOfDirectory(atPath: worktree.path) == [".git"])
    }

    @Test func modesLinksOddNamesAndTypeChangesComeBack() async throws {
        let odd = "line\nbreak \"q\" caf\u{e9} [1] *.txt"
        let dashed = " -dash.txt"
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: worktree.appending(path: "other.txt").path)
        try FileManager.default.createSymbolicLink(atPath: worktree.appending(path: "link").path, withDestinationPath: "tracked.txt")
        try FileManager.default.createSymbolicLink(atPath: worktree.appending(path: "dangling").path, withDestinationPath: "nowhere")
        try write(worktree, odd, "odd\n")
        try write(worktree, dashed, "dash\n")
        // A file that became a folder.
        try FileManager.default.removeItem(at: worktree.appending(path: "tracked.txt"))
        try write(worktree.appending(path: "tracked.txt"), "inside.txt", "inside\n")
        let record = try await archive()

        #expect(try await restore(record) == .restored)

        let mode = try FileManager.default.attributesOfItem(atPath: worktree.appending(path: "other.txt").path)[.posixPermissions] as? Int
        #expect(mode.map { $0 & 0o111 != 0 } == true)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: worktree.appending(path: "link").path) == "tracked.txt")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: worktree.appending(path: "dangling").path) == "nowhere")
        #expect(try read(worktree, odd) == "odd\n")
        #expect(try read(worktree, dashed) == "dash\n")
        #expect(try read(worktree.appending(path: "tracked.txt"), "inside.txt") == "inside\n")
    }

    @Test func renamesThatOnlyChangeCaseComeBack() async throws {
        try FileManager.default.createDirectory(at: worktree.appending(path: "Folder"), withIntermediateDirectories: true)
        try write(worktree, "Folder/inside.txt", "inside\n")
        try await git(worktree, "add", "-A")
        try await git(worktree, "commit", "-q", "-m", "folder")
        try await git(worktree, "mv", "tracked.txt", "Tracked.txt")
        try await git(worktree, "mv", "Folder", "aside")
        try await git(worktree, "mv", "aside", "folder")
        let record = try await archive()

        #expect(try await restore(record) == .restored)

        let names = try FileManager.default.contentsOfDirectory(atPath: worktree.path)
        #expect(names.contains("Tracked.txt") && !names.contains("tracked.txt"))
        #expect(try read(worktree, "folder/inside.txt") == "inside\n")
    }

    @Test func aFolderThatBecameAFileComesBack() async throws {
        try write(repo.appending(path: "docs"), "a.txt", "a\n")
        try await git(repo, "add", "-A")
        try await git(repo, "commit", "-q", "-m", "docs")
        try await git(worktree, "merge", "-q", "--ff-only", "main")
        try FileManager.default.removeItem(at: worktree.appending(path: "docs"))
        try write(worktree, "docs", "now a file\n")
        let record = try await archive()

        #expect(try await restore(record) == .restored)
        #expect(try read(worktree, "docs") == "now a file\n")
    }

    @Test func anIgnoredFileTheUserForceAddedComesBack() async throws {
        try write(worktree, "forced.log", "keep me\n")
        try await git(worktree, "add", "-f", "forced.log")
        let record = try await archive()

        #expect(try await restore(record) == .restored)
        #expect(try read(worktree, "forced.log") == "keep me\n")
    }

    /// The hook runs for the checkout, scribbles over a file and leaves one of its own, then fails.
    @Test(arguments: [true, false])
    func aFailingPostCheckoutHookDoesNotFailTheRestore(dirty: Bool) async throws {
        if dirty { try write(worktree, "tracked.txt", "mine\n") }
        let record = try await archive()
        let hooks = base.appending(path: "hooks")
        try write(hooks, "post-checkout", "#!/bin/sh\necho hooked > tracked.txt\ntouch hook-ran.log\necho 'hook failed' >&2\nexit 1\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hooks.appending(path: "post-checkout").path)
        try await git(repo, "config", "core.hooksPath", hooks.path)

        #expect(try await restore(record) == .restored)
        #expect(FileManager.default.fileExists(atPath: worktree.appending(path: "hook-ran.log").path))
        #expect(try read(worktree, "tracked.txt") == (dirty ? "mine\n" : "hooked\n"))
        #expect(try await git(repo, "for-each-ref", "refs/archipel") == "")
    }

    // MARK: Restoring into what is already there

    /// The app quit after saving and before deleting the folder.
    @Test func aHalfArchivedWorktreeIsLeftAsItIsAndTheRefGoes() async throws {
        try write(worktree, "tracked.txt", "mine\n")
        try write(worktree, "untracked.txt", "new\n")
        let record = try await client.saveForArchive(id: id, in: worktree)
        let statusBefore = try await git(worktree, "status", "--porcelain=v1")

        let outcome = try await client.restoreFromArchive(
            id: id, repository: repo, path: unresolvedBase.appending(path: "feature"), branch: "feature",
            head: record.head, snapshot: record.snapshot
        )

        #expect(outcome == .restored)
        #expect(try await git(worktree, "status", "--porcelain=v1") == statusBefore)
        #expect(try read(worktree, "tracked.txt") == "mine\n")
        #expect(try await git(repo, "for-each-ref", "refs/archipel") == "")
    }

    @Test func aHalfArchivedWorktreeWithHiddenEditsIsRecognized() async throws {
        try await git(worktree, "update-index", "--assume-unchanged", "tracked.txt")
        try write(worktree, "tracked.txt", "hidden edit\n")
        let record = try await client.saveForArchive(id: id, in: worktree)
        #expect(record.snapshot != nil)

        #expect(try await restore(record) == .restored)
        #expect(try await git(repo, "for-each-ref", "refs/archipel") == "")
    }

    /// `git worktree remove` that stopped partway leaves the worktree registered with files gone.
    @Test func aHalfDeletedWorktreeKeepsTheRef() async throws {
        try write(worktree, "untracked.txt", "new\n")
        let record = try await client.saveForArchive(id: id, in: worktree)
        let snapshot = try #require(record.snapshot)
        try FileManager.default.removeItem(at: worktree.appending(path: "untracked.txt"))

        #expect(try await restore(record) == .changesKept(commit: snapshot))
        #expect(try await git(repo, "rev-parse", ref) == snapshot)
    }

    @Test func anotherFolderAtThePathIsRefused() async throws {
        try write(worktree, "tracked.txt", "mine\n")
        let record = try await archive()
        try write(worktree, "someone-else.txt", "theirs\n")

        await #expect(throws: GitError.self) { _ = try await self.restore(record) }

        #expect(try FileManager.default.contentsOfDirectory(atPath: worktree.path) == ["someone-else.txt"])
        #expect(try await git(repo, "rev-parse", ref) == record.snapshot)
    }

    @Test func aWorktreeWhoseFolderWasDeletedByHandIsRestoredOverItsStaleEntry() async throws {
        try write(worktree, "tracked.txt", "mine\n")
        let record = try await client.saveForArchive(id: id, in: worktree)
        try FileManager.default.removeItem(at: worktree)

        let outcome = try await client.restoreFromArchive(
            id: id, repository: repo, path: unresolvedBase.appending(path: "feature"), branch: "feature",
            head: record.head, snapshot: record.snapshot
        )

        #expect(outcome == .restored)
        #expect(try read(worktree, "tracked.txt") == "mine\n")
    }

    // MARK: Failing and trying again

    @Test func aFailedRestoreLeavesTheRefAndNoWorktreeOrBranchAndCanBeRetried() async throws {
        try write(worktree, "unique.txt", "only in the snapshot\n")
        let record = try await archive()
        try await git(repo, "branch", "-D", "feature")
        // Losing the one blob only the snapshot has makes `git restore` fail.
        let blob = try await git(repo, "rev-parse", "\(try #require(record.snapshot)):unique.txt")
        let object = repo.appending(path: ".git/objects/\(blob.prefix(2))/\(blob.dropFirst(2))")
        try FileManager.default.removeItem(at: object)

        await #expect(throws: GitError.self) { _ = try await self.restore(record) }

        #expect(!FileManager.default.fileExists(atPath: worktree.path))
        #expect(try await git(repo, "worktree", "list", "--porcelain").contains(worktree.path) == false)
        #expect(try await git(repo, "branch", "--list", "feature") == "")
        #expect(try await git(repo, "rev-parse", ref) == record.snapshot)

        try write(base, "unique.txt", "only in the snapshot\n")
        #expect(try await git(repo, "hash-object", "-w", base.appending(path: "unique.txt").path) == blob)
        #expect(try await restore(record) == .restored)
        #expect(try read(worktree, "unique.txt") == "only in the snapshot\n")
    }

    @Test func deletingTheRefTwiceIsFine() async throws {
        _ = try await client.saveForArchive(id: id, in: worktree)
        try await client.deleteArchiveRef(id: id, in: repo)
        try await client.deleteArchiveRef(id: id, in: repo)
        #expect(try await git(repo, "for-each-ref", "refs/archipel") == "")
    }

    // MARK: Helpers

    /// Saves and deletes the folder, as the app does.
    private func archive() async throws -> GitArchiveRecord {
        let record = try await client.saveForArchive(id: id, in: worktree)
        try await client.removeWorktree(repository: repo, path: worktree, force: true)
        #expect(!FileManager.default.fileExists(atPath: worktree.path))
        return record
    }

    private func restore(_ record: GitArchiveRecord) async throws -> GitArchiveRestoration {
        try await client.restoreFromArchive(
            id: id, repository: repo, path: worktree, branch: "feature", head: record.head, snapshot: record.snapshot
        )
    }

    private func write(_ folder: URL, _ name: String, _ text: String) throws {
        let file = folder.appending(path: name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: false, encoding: .utf8)
    }

    private func read(_ folder: URL, _ name: String) throws -> String {
        try String(contentsOf: folder.appending(path: name), encoding: .utf8)
    }

    @discardableResult
    private func git(_ folder: URL, _ arguments: String...) async throws -> String {
        let result = try await runProcess(URL(filePath: "/usr/bin/git"), ["-C", folder.path] + arguments)
        guard result.status == 0 else {
            throw GitError(message: "git \(arguments.joined(separator: " ")) failed: \(String(decoding: result.stderr, as: UTF8.self))")
        }
        return result.text
    }
}
