import Foundation
import RemoteFolderKit
import Testing
import TestSupport
@testable import GitKit

/// The decoy is a repository with changes, so a git call that reached it would have an answer.
struct RemoteFolderGitTests {
    let decoy: RemoteDecoy
    let git = GitClient(moveToTrash: { _ in Issue.record("Nothing here may be trashed") })

    init() async throws {
        decoy = try RemoteDecoy()
        for arguments in [
            ["init", "-q", "-b", "main"],
            ["-c", "user.name=Tests", "-c", "user.email=tests@example.invalid", "commit", "-q", "--allow-empty", "-m", "first"],
        ] {
            let output = try await runProcess(URL(filePath: "/usr/bin/git"), arguments, in: decoy.local)
            try #require(output.status == 0)
        }
    }

    @Test func gitRefusesARemoteRepository() async throws {
        let before = try decoy.snapshot()
        let folder = decoy.remote
        let change = GitFileChange(path: RemoteDecoy.fileName, kind: .untracked)

        // These can work over there, but nobody is connected.
        await #expect(throws: RemoteCommandError.notConnected) { try await git.status(in: folder) }
        await #expect(throws: RemoteCommandError.notConnected) { try await git.worktrees(of: folder) }
        await #expect(throws: RemoteCommandError.notConnected) { try await git.checkIsRepository(folder) }
        await #expect(throws: RemoteCommandError.notConnected) { try await git.listFiles(in: folder) }
        await #expect(throws: RemoteCommandError.notConnected) { try await git.stageAll(in: folder) }
        await #expect(throws: GitCommitOutcomeUnknownError.self) { try await git.commit(message: "x", in: folder) }
        await #expect(throws: RemoteCommandError.notConnected) { try await git.discardUnstaged([change], in: folder) }
        await #expect(throws: RemoteFolderError()) { try await git.fetch(in: folder) }
        // Reports every failure to read the worktree in words of its own.
        await #expect(throws: (any Error).self) { try await git.saveForArchive(id: UUID(), in: folder) }
        await #expect(throws: RemoteFolderError()) {
            try await git.addWorktree(repository: folder, path: decoy.local.appending(path: "new"), branch: "new", createBranch: true)
        }
        #expect(await !git.isRepository(folder))
        #expect(await git.currentBranch(in: folder) == nil)
        #expect(await git.commonDirectory(of: folder) == nil)
        // A URL made from the remote one's path.
        await #expect(throws: RemoteFolderError()) { try await git.status(in: URL(filePath: folder.path)) }
        #expect(try decoy.snapshot() == before)
    }

    @Test func ghRefusesARemoteRepository() async {
        await #expect(throws: RemoteFolderError()) {
            try await GitProcess.run(URL(filePath: "/usr/bin/touch"), ["touched"], in: decoy.remote, environment: [:], lane: .lookup)
        }
    }

    @Test func gitRefusesARemotePathForALocalRepository() async throws {
        let before = try decoy.snapshot()
        let remote = decoy.remote.appending(path: "tree")
        await #expect(throws: RemoteFolderError()) {
            try await git.addWorktree(repository: decoy.local, path: remote, branch: "main", createBranch: false)
        }
        await #expect(throws: RemoteFolderError()) { try await git.removeWorktree(repository: decoy.local, path: remote, force: true) }
        await #expect(throws: RemoteFolderError()) { try await git.repairWorktrees(in: decoy.local, paths: [remote]) }
        await #expect(throws: RemoteFolderError()) { try await git.clone(decoy.local.path, to: remote) { _ in } }
        #expect(try decoy.snapshot() == before)
    }

    @MainActor
    @Test func aRemoteGitDirectoryIsNotWatched() {
        let watcher = GitMetadataWatcher(directory: decoy.remote.appending(path: ".git")) { _ in Issue.record("Nothing is watched") }
        #expect(!watcher.isRunning)
        #expect(watcher.directory.isRemote)
    }

    @Test func listedWorktreesAreOnTheRepositorysMachine() throws {
        let output = "worktree /home/me/repo\0branch refs/heads/main\0\0worktree /home/me/my tree\0branch refs/heads/x\0prunable gone\0\0"
        let entries = GitParser.worktrees(output, of: decoy.remote)
        let paths = try entries.map { try #require(RemotePath($0.path)) }
        #expect(paths.map(\.absolutePath) == ["/home/me/repo", "/home/me/my tree"])
        #expect(Set(paths.map(\.machine)) == [RemotePath(decoy.remote)?.machine])
        #expect(entries.map(\.isMain) == [true, false])
        #expect(GitParser.worktrees(output, of: decoy.local).map(\.path.isFileURL) == [true, true])
    }
}
