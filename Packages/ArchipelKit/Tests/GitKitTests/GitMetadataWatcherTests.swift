import Foundation
import Testing
import TestSupport
@testable import GitKit

@MainActor
final class GitMetadataWatcherTests {
    let base: URL
    let repo: URL

    init() async throws {
        base = FileManager.default.temporaryDirectory.appending(path: "GitMetadataWatcherTests-\(UUID().uuidString)")
        repo = base.appending(path: "repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await git("init", "-q", "-b", "main")
        try await git("-c", "user.name=Tests", "-c", "user.email=tests@example.invalid", "commit", "-q", "--allow-empty", "-m", "first")
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    @Test func commonDirectoryIsSharedByLinkedWorktrees() async throws {
        let linked = base.appending(path: "linked")
        try await git("worktree", "add", "-q", "-b", "feature", linked.path)
        let client = GitClient()

        let fromMain = try #require(await client.commonDirectory(of: repo))
        let fromLinked = try #require(await client.commonDirectory(of: linked))

        #expect(fromMain.resolvingSymlinksInPath() == fromLinked.resolvingSymlinksInPath())
        #expect(fromMain.lastPathComponent == ".git")
        #expect(await client.commonDirectory(of: base) == nil)
    }

    /// What tells a push (remote branch where the local one is) from a fetch of someone else's commits.
    @Test func refsMatchComparesCommits() async throws {
        let client = GitClient()
        try await git("update-ref", "refs/remotes/origin/main", "HEAD")
        #expect(await client.refsMatch("refs/remotes/origin/main", "refs/heads/main", in: repo))

        try await git("-c", "user.name=Tests", "-c", "user.email=tests@example.invalid", "commit", "-q", "--allow-empty", "-m", "second")
        #expect(await !client.refsMatch("refs/remotes/origin/main", "refs/heads/main", in: repo))
        #expect(await !client.refsMatch("refs/remotes/origin/missing", "refs/heads/main", in: repo))
    }

    @Test func reportsBranchSwitchButNotStatus() async throws {
        var changes: Set<GitMetadataChange> = []
        let watcher = GitMetadataWatcher(directory: repo.appending(path: ".git"), latency: 0.05) { batch in
            changes.formUnion(batch.paths.compactMap(GitMetadataChange.init(relativePath:)))
        }
        defer { watcher.stop() }
        #expect(watcher.isRunning)
        // FSEvents can report writes from just before the stream started, and any report can be late.
        // They come in order, so a new branch shows that all before it is in.
        try await git("branch", "settled")
        try await waitUntil { changes.contains(.localBranch("settled")) }
        changes.removeAll()

        try await git("status")
        try await git("branch", "after-status")
        try await waitUntil { changes.contains(.localBranch("after-status")) }
        #expect(changes.subtracting([.localBranch("settled"), .localBranch("after-status")]).isEmpty)

        try await git("switch", "-q", "-c", "feature")
        try await waitUntil { changes.isSuperset(of: [.head(worktree: nil), .localBranch("feature")]) }
    }

    @Test func missingFolderDoesNotCrash() async throws {
        let watcher = GitMetadataWatcher(directory: base.appending(path: "nowhere/.git")) { _ in }
        watcher.stop()
        watcher.stop()
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(condition())
    }

    private func git(_ arguments: String...) async throws {
        let result = try await runProcess(URL(filePath: "/usr/bin/git"), ["-C", repo.path] + arguments)
        guard result.status == 0 else { throw CocoaError(.executableLoad) }
    }
}
