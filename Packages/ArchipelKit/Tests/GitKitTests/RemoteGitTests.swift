import Foundation
import RemoteFolderKit
import Synchronization
import Testing
import TestSupport
@testable import GitKit

/// The operations that work for a repository on another machine, against a real git there.
struct RemoteGitTests {
    let machine: PretendMachine
    let git = GitClient(moveToTrash: { _ in Issue.record("Nothing here may be trashed") })
    let repository: URL

    init() async throws {
        machine = try await PretendMachine()
        repository = try machine.url("my repo")
        try await machine.sh(#"""
            printf '[user]\n\tname = Tests\n\temail = tests@example.invalid\n' > .gitconfig
            mkdir origin "my repo"
            git init -q --bare origin
            cd "my repo"
            git init -q
            git symbolic-ref HEAD refs/heads/main
            echo one > file; git add .; git commit -q -m first
            git remote add origin ../origin
            git push -q origin main:feature/remote; git push -q -u origin main
            """#)
    }

    private func place(_ url: URL?) -> String? { url.flatMap(RemotePath.init)?.absolutePath }

    @Test func readsTheRepository() async throws {
        #expect(await git.isRepository(repository))
        #expect(try await !git.checkIsRepository(machine.url()))
        #expect(try await !git.checkIsRepository(machine.url("nowhere")))
        #expect(await git.currentBranch(in: repository) == "main")
        #expect(place(await git.commonDirectory(of: repository)) == machine.home + "/my repo/.git")
        #expect(await git.rootCommits(in: repository) == [try await machine.sh("git -C 'my repo' rev-parse HEAD").trimmingCharacters(in: .newlines)])
        #expect(try await git.localBranches(in: repository) == ["main"])
        #expect(try await Set(git.remoteBranches(in: repository)) == ["origin/main", "origin/feature/remote"])
        #expect(await git.remoteDefaultBranch(in: repository) == "origin/main")
        #expect(await git.remoteTrackingBranch("origin/feature/remote", in: repository)?.branch == "feature/remote")
        #expect(await git.remoteNames(in: repository) == ["origin"])
        #expect(await git.hasRemote(in: repository))
        #expect(await git.originURL(in: repository) == "../origin")
        #expect(await git.isValidBranchName("a/b", in: repository))
        #expect(await !git.isValidBranchName("a..b", in: repository))
        #expect(await git.refsMatch("refs/heads/main", "refs/remotes/origin/main", in: repository))
        #expect(await !git.refsMatch("refs/heads/main", "refs/heads/none", in: repository))

        try await machine.sh("cd 'my repo'; echo two > file; echo x > 'ü new'; echo y > staged; git add staged")
        let status = try await git.status(in: repository)
        #expect(status.staged.map(\.path) == ["staged"])
        #expect(status.unstaged.map(\.path) == ["file", "ü new"])
        #expect(status.upstream == "origin/main")
        #expect(try await git.summary(in: repository).changedFiles == 3)
    }

    @Test(arguments: ["tree", "it's a \"tree\" $x", "größe 日本語", "-dash"]) func addsAndRemovesAWorktree(_ name: String) async throws {
        // Leading folders are git's to make.
        let path = try machine.url("trees/\(name)")
        try await git.addWorktree(repository: repository, path: path, branch: "new", createBranch: true, base: "origin/main")
        let entries = try await git.worktrees(of: repository)
        #expect(entries.map { place($0.path) } == [machine.home + "/my repo", machine.home + "/trees/" + name])
        #expect(entries.map(\.branch) == ["main", "new"])
        #expect(entries.map(\.isMain) == [true, false])
        #expect(await git.currentBranch(in: path) == "new")
        #expect(place(await git.commonDirectory(of: path)) == machine.home + "/my repo/.git")
        #expect(try await git.status(in: path).upstream == nil)

        try await machine.sh("cd ./trees/*; echo x > untracked")
        await #expect(throws: GitError.self) { try await git.removeWorktree(repository: repository, path: path) }
        try await git.removeWorktree(repository: repository, path: path, force: true)
        #expect(try await git.worktrees(of: repository).count == 1)
        #expect(try await RemoteFolderListing.existing([path]).isEmpty)
        #expect(try await git.deleteBranch("new", in: repository) == .deleted)
    }

    @Test func tracksARemoteBranchAndSwitches() async throws {
        let path = try machine.url("tree")
        try await git.addWorktree(repository: repository, path: path, branch: "feature/remote", tracking: "origin/feature/remote")
        #expect(try await git.status(in: path).upstream == "origin/feature/remote")
        try await git.switchBranch(to: .new("other", base: nil), in: path)
        try await git.renameBranch("other", to: "renamed", in: path)
        #expect(await git.currentBranch(in: path) == "renamed")
        await #expect(throws: GitError.self) { try await git.switchBranch(to: .local("main"), in: path) }
        try await machine.sh("cd tree; git commit -q --allow-empty -m more")
        try await git.switchBranch(to: .local("feature/remote"), in: path)
        #expect(try await git.deleteBranch("renamed", in: repository) == .keptUnmerged)
        let tip = try await machine.sh("git -C tree rev-parse renamed").trimmingCharacters(in: .newlines)
        #expect(try await git.deleteBranch("renamed", in: repository, mergedHead: tip) == .deleted)
    }

    /// The worktree is there and stays, whatever the hook says. It is asked for through a symlink,
    /// while git lists where that leads.
    @Test func aFailingHookDoesNotLoseTheWorktree() async throws {
        try await machine.sh(#"mkdir real; ln -s real link; printf '#!/bin/sh\nexit 3\n' > "my repo/.git/hooks/post-checkout"; chmod +x "my repo/.git/hooks/post-checkout""#)
        try await git.addWorktree(repository: repository, path: machine.url("link/tree"), branch: "new", createBranch: true)
        #expect(try await git.worktrees(of: repository).last.flatMap { place($0.path) } == machine.home + "/real/tree")
    }

    @Test func aFailedAddTakesItsBranchBack() async throws {
        try await machine.sh("mkdir taken; echo x > taken/file")
        await #expect(throws: GitError.self) {
            try await git.addWorktree(repository: repository, path: machine.url("taken"), branch: "new", createBranch: true)
        }
        #expect(try await git.localBranches(in: repository) == ["main"])
    }

    /// Writes run hooks, which need what the user's shell puts on the PATH. Reads don't wait for it.
    @Test func hooksSeeTheUsersPATHAndNothingOfThisMac() async throws {
        try await machine.sh(#"""
            mkdir tools; printf '#!/bin/sh\nenv > "$HOME/seen"\n' > tools/only-here; chmod +x tools/only-here
            echo 'PATH="$HOME/tools:$PATH"; export PATH' > .profile
            printf '#!/bin/sh\nonly-here\n' > "my repo/.git/hooks/post-checkout"; chmod +x "my repo/.git/hooks/post-checkout"
            """#)
        try await git.addWorktree(repository: repository, path: machine.url("tree"), branch: "new", createBranch: true)
        let seen = Set(try await machine.sh("cat seen").split(separator: "\n").map(String.init))
        #expect(seen.contains("GIT_TERMINAL_PROMPT=0") && seen.contains("GIT_ASKPASS=") && seen.contains("SSH_ASKPASS_REQUIRE=never"))
        let names = Set(seen.compactMap { $0.split(separator: "=").first.map(String.init) })
        #expect(names.isDisjoint(with: ["TMPDIR", "SSH_AUTH_SOCK", "GIT_SSH_COMMAND", "__CFBundleIdentifier", "XPC_SERVICE_NAME"]), "\(names)")
        #expect(machine.commands.allSatisfy { ["git", "/bin/sh"].contains($0.argv[0]) })
    }

    @Test func onlyReviewedOperationsLeaveThisMac() async throws {
        let before = machine.commands.count
        let change = GitFileChange(path: "file", kind: .modified)
        await #expect(throws: RemoteFolderError()) { try await git.fetch(in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.push(in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.pull(in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.stage(["file"], in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.stageAll(in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.unstageAll(in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.commit(message: "x", in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.discardUnstaged([change], in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.discardStaged([change], in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.diff(path: "file", staged: false, in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.fileDiff(path: "file", staged: false, in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.fileDiffSize(path: "file", staged: false, in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.diffStat(in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.listFiles(in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.conflicts(withBase: "main", in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.repairWorktrees(in: repository) }
        await #expect(throws: RemoteFolderError()) { try await git.snapshotCheckpoint(ref: "refs/x", message: "x", in: repository) }
        await #expect(throws: (any Error).self) { try await git.saveForArchive(id: UUID(), in: repository) }
        await #expect(throws: RemoteFolderError()) {
            try await git.restoreFromArchive(id: UUID(), repository: repository, path: machine.url("x"), branch: nil, head: "HEAD", snapshot: nil)
        }
        #expect(try await git.recentSubjects(count: 3, in: repository).isEmpty)
        #expect(await git.headCommit(in: repository) == nil)
        #expect(await git.obstacleToCommitting(in: repository) != nil)
        #expect(machine.commands.count == before)
    }

    @Test func aFolderOfAnotherPlaceIsRefused() async throws {
        let decoy = try RemoteDecoy()
        let before = (machine.commands.count, try decoy.snapshot())
        for path in [decoy.local.appending(path: "new"), decoy.remote.appending(path: "new"), URL(filePath: repository.path)] {
            await #expect(throws: RemoteFolderError()) { try await git.addWorktree(repository: repository, path: path, branch: "b", createBranch: true) }
            await #expect(throws: RemoteFolderError()) { try await git.addWorktree(repository: repository, path: path, branch: "b", tracking: "origin/main") }
            await #expect(throws: RemoteFolderError()) { try await git.removeWorktree(repository: repository, path: path, force: true) }
        }
        // The path of a remote URL that lost its scheme, on its way to git.
        await #expect(throws: RemoteFolderError()) {
            try await GitProcess.run(["status", decoy.remote.path], in: repository, readOnly: true, reach: .anyMachine)
        }
        #expect(machine.commands.count == before.0)
        #expect(try decoy.snapshot() == before.1)
    }

    // MARK: The machine misbehaves

    private func folder(_ answer: @escaping @Sendable (RemoteCommand) async throws -> RemoteCommandOutput) throws -> URL {
        try #require(RemotePath(machine: ScriptedMachine.register(answer), absolutePath: "/home/me/repo")).url(isDirectory: true)
    }

    @Test func aMachineWithoutGitSaysSo() async throws {
        let missing = try folder { throw RemoteCommandError.programNotFound($0.argv[0]) }
        await #expect(throws: RemoteCommandError.programNotFound("git")) { try await git.status(in: missing) }
        await #expect(throws: RemoteCommandError.programNotFound("git")) { try await git.checkIsRepository(missing) }
        #expect(RemoteCommandError.programNotFound("git").localizedDescription == "Git isn't installed on the machine.")
        let stub = try folder { _ in .printed("", status: 1, stderr: "xcode-select: note: No developer tools were found, requesting install.") }
        await #expect(throws: RemoteCommandError.programNotFound("git")) { try await git.checkIsRepository(stub) }
    }

    @Test func gitThatOnlyTheUsersPATHLeadsToIsFound() async throws {
        let folder = try folder { command in
            if command.argv[0] == "/bin/sh" { return .printed("\u{1}archipel\u{1}/nix/bin\0\u{1}end\u{1}") }
            guard command.environment["PATH"] == "/nix/bin" else { throw RemoteCommandError.programNotFound("git") }
            return .printed("true\n")
        }
        #expect(try await git.checkIsRepository(folder))
    }

    /// Reads poll all the time and must not wait for a slow profile. Writes may run hooks.
    @Test func onlyAWriteWaitsForTheUsersPATH() async throws {
        let paths = Mutex<[String?]>([])
        let answer: @Sendable (RemoteCommand) async throws -> RemoteCommandOutput = { command in
            if command.argv[0] == "/bin/sh" { return .printed("\u{1}archipel\u{1}/nix/bin\0\u{1}end\u{1}") }
            paths.withLock { $0.append(command.environment["PATH"] ?? nil) }
            return .printed("true\n")
        }
        // A machine each, since the first command of any kind has the PATH looked up for the next.
        #expect(try await git.checkIsRepository(folder(answer)))
        try await git.renameBranch("a", to: "b", in: folder(answer))
        #expect(paths.withLock { $0 } == [nil, "/nix/bin"])
    }

    @Test func whatItPrintsStaysOverThere() async throws {
        let folder = try folder { _ in
            .printed("worktree ../../Users\0\0worktree /etc\0branch refs/heads/x\0\0worktree file:///etc\0\0worktree /a/../b\0\0worktree /.archipel-remote/x\0\0")
        }
        let entries = try await git.worktrees(of: folder)
        #expect(entries.map { place($0.path) } == ["/etc", "/.archipel-remote/x"])
        #expect(entries.allSatisfy { $0.path.isRemote && !$0.path.isFileURL && RemotePath.areOnSameMachine($0.path, folder) })
        // The one git listed first was the main one, and could not be used.
        #expect(entries.allSatisfy { !$0.isMain })
    }

    @Test func tooManyEntriesAreRefused() async throws {
        let folder = try folder { _ in .printed(String(repeating: "? a\0", count: 200_001)) }
        await #expect(throws: RemoteCommandError.outputTooLarge) { try await git.status(in: folder) }
    }

    @Test func errorsAreShownWithoutControlCharacters() async throws {
        let folder = try folder { _ in .printed("", status: 128, stderr: "fatal: \u{1B}[31mno\u{202E}\u{7}\n") }
        let error = await #expect(throws: GitError.self) { try await git.status(in: folder) }
        #expect(error?.message == "fatal: [31mno")
    }

    @Test func aWriteIsNotCutShortByItsCaller() async throws {
        let finished = Mutex(false)
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        let folder = try folder { command in
            guard command.argv[0] == "git" else { throw RemoteCommandError.timedOut }
            started.continuation.finish()
            for await _ in release.stream {}
            finished.withLock { $0 = !Task.isCancelled }
            return .printed("")
        }
        let work = Task { try await git.renameBranch("a", to: "b", in: folder) }
        for await _ in started.stream {}
        work.cancel()
        release.continuation.finish()
        try await work.value
        #expect(finished.withLock { $0 })
    }

    @MainActor @Test func aLostConnectionIsNotAFolderWithoutARepository() async throws {
        let state = GitWorktreeState(root: repository, environment: GitStateEnvironment(looksUpPullRequests: { false }))
        await state.refresh()
        #expect(state.isRepository == true && state.status?.branch == "main" && state.remotes == ["origin"])
        machine.disconnect()
        await state.refresh()
        #expect(state.isRepository == true && state.status?.branch == "main")
        #expect(state.refreshError == RemoteCommandError.notConnected.localizedDescription)
        machine.connect()
        await state.refresh()
        #expect(state.refreshError == nil)
        try await machine.sh("rm -rf 'my repo/.git'")
        await state.refresh()
        #expect(state.isRepository == false)
    }
}
