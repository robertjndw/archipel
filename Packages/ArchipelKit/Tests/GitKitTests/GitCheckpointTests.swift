import Foundation
import Testing
import TestSupport
@testable import GitKit

/// Checkpoints are what an orchestrator run reviews between and resumes from. A snapshot has to
/// capture everything while leaving the user's index, HEAD and branch alone.
final class GitCheckpointTests {
    let repo: URL
    let client = GitClient()
    let runID = UUID()

    init() async throws {
        repo = FileManager.default.temporaryDirectory.appending(path: "GitCheckpointTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await git("init", "-q", "-b", "main")
        try await git("config", "user.name", "Tests")
        try await git("config", "user.email", "tests@example.invalid")
        try await git("config", "commit.gpgsign", "false")
        try write("one\n", to: "tracked.txt")
        try write("ignored.log\n", to: ".gitignore")
        try await git("add", "-A")
        try await git("commit", "-q", "-m", "first")
    }

    deinit {
        try? FileManager.default.removeItem(at: repo)
    }

    @Test func aSnapshotHoldsTheWholeWorkingTreeAndChangesNothingTheUserSees() async throws {
        try write("two\n", to: "tracked.txt")
        try write("new\n", to: "untracked.txt")
        try write("noise\n", to: "ignored.log")
        try write("staged\n", to: "staged.txt")
        try await git("add", "staged.txt")
        let head = try await git("rev-parse", "HEAD")
        let statusBefore = try await git("status", "--porcelain=v1")

        let ref = GitClient.checkpointRef(runID: runID, index: 1)
        let snapshot = try await client.snapshotCheckpoint(ref: ref, message: "after T1", in: repo)

        #expect(try await git("rev-parse", "HEAD") == head)
        #expect(try await git("status", "--porcelain=v1") == statusBefore)
        #expect(try await git("rev-parse", ref) == snapshot)
        #expect(try await git("show", "\(snapshot):tracked.txt") == "two")
        #expect(try await git("show", "\(snapshot):untracked.txt") == "new")
        #expect(try await git("show", "\(snapshot):staged.txt") == "staged")
        let files = try await git("ls-tree", "-r", "--name-only", snapshot)
        #expect(!files.contains("ignored.log"))
        #expect(try await git("rev-parse", "\(snapshot)^") == head)
        // No branch or tag appeared: the snapshot is the app's own bookkeeping.
        #expect(try await git("for-each-ref", "--format=%(refname)", "refs/heads", "refs/tags") == "refs/heads/main")
    }

    @Test func twoSnapshotsDiffToWhatChangedBetweenThem() async throws {
        let first = try await client.snapshotCheckpoint(ref: GitClient.checkpointRef(runID: runID, index: 0), message: "base", in: repo)
        try write("changed\n", to: "tracked.txt")
        try write("added\n", to: "added.txt")
        let second = try await client.snapshotCheckpoint(ref: GitClient.checkpointRef(runID: runID, index: 1), message: "after", in: repo)

        let names = try await git("diff", "--name-only", first, second)
        #expect(Set(names.split(separator: "\n").map(String.init)) == ["added.txt", "tracked.txt"])
    }

    @Test func aSnapshotNeedsNoIdentityAndNoCommitYet() async throws {
        let empty = FileManager.default.temporaryDirectory.appending(path: "GitCheckpointTests-empty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        _ = try await runProcess(URL(filePath: "/usr/bin/git"), ["-C", empty.path, "init", "-q", "-b", "main"])
        try "hello\n".write(to: empty.appending(path: "a.txt"), atomically: true, encoding: .utf8)
        #expect(await client.headCommit(in: empty) == nil)

        let snapshot = try await client.snapshotCheckpoint(ref: GitClient.checkpointRef(runID: runID, index: 0), message: "base", in: empty)

        let shown = try await runProcess(URL(filePath: "/usr/bin/git"), ["-C", empty.path, "show", "\(snapshot):a.txt"])
        #expect(shown.text.trimmingCharacters(in: .whitespacesAndNewlines) == "hello")
        #expect(await client.headCommit(in: empty) == nil)
    }

    @Test func aCommitCheckpointCommitsEverythingOnTheBranch() async throws {
        try write("two\n", to: "tracked.txt")
        try write("new\n", to: "untracked.txt")

        let commit = try await client.commitCheckpoint(message: "orchestrator: T1 add things", in: repo)

        #expect(try await git("rev-parse", "HEAD") == commit)
        #expect(try await git("status", "--porcelain=v1") == "")
        #expect(try await git("log", "-1", "--format=%s") == "orchestrator: T1 add things")
    }

    @Test func aCommitCheckpointWithNothingToCommitReturnsHead() async throws {
        let head = try await git("rev-parse", "HEAD")
        #expect(try await client.commitCheckpoint(message: "nothing", in: repo) == head)
        #expect(try await git("rev-list", "--count", "HEAD") == "1")
    }

    @Test func theFilesBetweenCheckpointsAreWhatATaskChanged() async throws {
        let start = try await client.snapshotCheckpoint(ref: GitClient.checkpointRef(runID: runID, index: 0), message: "start", in: repo)
        // Nothing to commit names an older commit, which must not count as this task's.
        let unchanged = try await client.commitCheckpoint(message: "nothing", in: repo)
        #expect(try await client.changedFiles(from: start, to: unchanged, in: repo) == [])
        try write("two\n", to: "tracked.txt")
        try write("new\n", to: "a new file.txt")
        let commit = try await client.commitCheckpoint(message: "T1", in: repo)
        #expect(try await client.changedFiles(from: start, to: commit, in: repo).sorted() == ["a new file.txt", "tracked.txt"])
    }

    @Test func aRejectingHookFailsTheCommitCheckpointWithItsMessage() async throws {
        let hook = repo.appending(path: ".git/hooks/pre-commit")
        try "#!/bin/sh\necho 'lint failed' >&2\nexit 1\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        try write("two\n", to: "tracked.txt")

        await #expect(throws: GitError.self) {
            _ = try await client.commitCheckpoint(message: "blocked", in: repo)
        }
    }

    @Test func deletingARunsRefsLeavesOtherRunsAlone() async throws {
        let other = UUID()
        _ = try await client.snapshotCheckpoint(ref: GitClient.checkpointRef(runID: runID, index: 0), message: "a", in: repo)
        _ = try await client.snapshotCheckpoint(ref: GitClient.checkpointRef(runID: runID, index: 1), message: "b", in: repo)
        _ = try await client.snapshotCheckpoint(ref: GitClient.checkpointRef(runID: other, index: 0), message: "c", in: repo)

        try await client.deleteRefs(under: GitClient.checkpointRefPrefix(runID: runID), in: repo)

        let left = try await git("for-each-ref", "--format=%(refname)", "refs/archipel")
        #expect(left == GitClient.checkpointRef(runID: other, index: 0))
    }

    private func write(_ text: String, to name: String) throws {
        try text.write(to: repo.appending(path: name), atomically: true, encoding: .utf8)
    }

    @discardableResult
    private func git(_ arguments: String...) async throws -> String {
        let result = try await runProcess(URL(filePath: "/usr/bin/git"), ["-C", repo.path] + arguments)
        guard result.status == 0 else { throw GitError(message: "git \(arguments.joined(separator: " ")) failed") }
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension GitCheckpointTests {
    @Test func aCleanTreeAtRestIsNoObstacleToCommitting() async throws {
        #expect(try await client.obstacleToCommitting(in: repo) == nil)
    }

    @Test func uncommittedWorkIsAnObstacleToCommitting() async throws {
        try "mine\n".write(to: repo.appending(path: "notes.txt"), atomically: true, encoding: .utf8)
        #expect(try await client.obstacleToCommitting(in: repo)?.contains("aren't committed") == true)
    }

    @Test func aMergeInProgressIsAnObstacleToCommitting() async throws {
        let head = try await runProcess(URL(filePath: "/usr/bin/git"), ["-C", repo.path, "rev-parse", "HEAD"]).text
        try head.write(to: repo.appending(path: ".git/MERGE_HEAD"), atomically: true, encoding: .utf8)
        #expect(try await client.obstacleToCommitting(in: repo)?.contains("merge") == true)
    }
}
