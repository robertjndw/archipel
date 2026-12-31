import Foundation
import Testing
import TestSupport
@testable import GitKit

final class GitClientRemoteTests {
    let base: URL
    let repo: URL
    let git = GitClient()

    init() async throws {
        let temp = realpath(FileManager.default.temporaryDirectory.path, nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
        base = URL(filePath: temp).appending(path: "GitKitRemoteTests-\(UUID().uuidString)")
        repo = base.appending(path: "repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await sh("init", "-q", "-b", "main")
        try await sh("config", "user.name", "GitKit Tests")
        try await sh("config", "user.email", "tests@example.invalid")
        try await sh("config", "commit.gpgsign", "false")
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    @Test func commitsOnAnUnbornBranch() async throws {
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)
        #expect(try await shOutput("log", "-1", "--format=%s") == "first")
        #expect(try await git.status(in: repo).staged.isEmpty)
    }

    @Test func preservesMultiLineAndDashLeadingMessages() async throws {
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "feat: subject\n\nbody line one\nbody line two", in: repo)
        #expect(try await shOutput("log", "-1", "--format=%B") == "feat: subject\n\nbody line one\nbody line two")

        try write("b.txt", "b\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "--amend -m nope", in: repo)
        #expect(try await shOutput("log", "-1", "--format=%s") == "--amend -m nope")
        #expect(try await shOutput("rev-list", "--count", "HEAD") == "2")
    }

    @Test func commitFailureCarriesGitsMessage() async throws {
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)

        let hook = repo.appending(path: ".git/hooks/pre-commit")
        try "#!/bin/sh\necho 'rejected by hook' >&2\nexit 1\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        try write("b.txt", "b\n")
        try await git.stageAll(in: repo)

        do {
            try await git.commit(message: "second", in: repo)
            Issue.record("expected the hook to reject the commit")
        } catch let error as GitError {
            #expect(error.message.contains("rejected by hook"))
        }
    }

    @Test func pushSetsUpstreamThenPushesAgain() async throws {
        let remote = try await makeBareRemote()
        try await sh("remote", "add", "origin", remote.path)
        #expect(await git.hasRemote(in: repo))

        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "one", in: repo)
        var summary = try await git.summary(in: repo)
        #expect(summary.upstream == nil)

        try await git.push(in: repo)
        summary = try await git.summary(in: repo)
        #expect(summary.upstream == "origin/main")
        #expect(summary.ahead == 0)

        try write("b.txt", "b\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "two", in: repo)
        #expect(try await git.summary(in: repo).ahead == 1)

        try await git.push(in: repo)
        #expect(try await git.summary(in: repo).ahead == 0)
        let remoteHead = try await shOutput("--git-dir", remote.path, "rev-list", "--count", "main", dir: false)
        #expect(remoteHead == "2")
    }

    @Test func pushAfterRenameLeavesOnlyTheNewNameOnTheRemote() async throws {
        let remote = try await makeBareRemote()
        try await sh("remote", "add", "origin", remote.path)
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "one", in: repo)
        let wt = base.appending(path: "wt-renamed")
        try await git.addWorktree(repository: repo, path: wt, branch: "quiet-harbor", createBranch: true, base: "main")

        try await git.renameBranch("quiet-harbor", to: "feature/real", in: wt)
        try await git.push(in: wt)

        let heads = try await shOutput("--git-dir", remote.path, "for-each-ref", "--format=%(refname:short)", "refs/heads/", dir: false)
        #expect(heads == "feature/real")
    }

    @Test func pushRefusesDetachedHeadAndMissingOrigin() async throws {
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "one", in: repo)
        #expect(await !git.hasRemote(in: repo))

        do {
            try await git.push(in: repo)
            Issue.record("expected a push without a remote to be refused")
        } catch let error as GitError {
            #expect(error.message.contains("no remote"))
        }

        try await sh("checkout", "-q", "--detach")
        do {
            try await git.push(in: repo)
            Issue.record("expected detached HEAD to be refused")
        } catch let error as GitError {
            #expect(error.message.contains("detached"))
        }
    }

    @Test func listFilesCoversTrackedUntrackedAndSkipsIgnoredAndDeleted() async throws {
        try write(".gitignore", "*.log\nbuild/\n")
        try write("src/main.swift", "x\n")
        try write("doomed.txt", "x\n")
        try write("dir with space/é.txt", "x\n")
        try await sh("add", "-A")
        try await sh("commit", "-q", "-m", "init")

        try write("untracked.txt", "u\n")
        try write("debug.log", "ignored\n")
        try write("build/out.o", "ignored\n")
        try FileManager.default.removeItem(at: repo.appending(path: "doomed.txt"))
        try write("src/main.swift", "changed\n")

        let files = try await git.listFiles(in: repo)
        #expect(files.sorted() == [".gitignore", "dir with space/é.txt", "src/main.swift", "untracked.txt"])
    }

    @Test func listFilesIsRelativeToTheFolderItIsRunIn() async throws {
        try write("top.txt", "x\n")
        try write("sub/inner.txt", "x\n")
        try await git.stageAll(in: repo)
        #expect(try await git.listFiles(in: repo.appending(path: "sub")) == ["inner.txt"])
    }

    @Test func summaryCountsChangedFilesOncePerPath() async throws {
        try write("a.txt", "a\n")
        try write("b.txt", "b\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "init", in: repo)

        try write("a.txt", "staged\n")
        try await git.stage(["a.txt"], in: repo)
        try write("a.txt", "staged and modified again\n")
        try write("b.txt", "changed\n")
        try write("new/one.txt", "1\n")
        try write("new/two.txt", "2\n")

        let summary = try await git.summary(in: repo)
        #expect(summary.branch == "main")
        // a.txt once, b.txt once, and each file of the untracked directory, as the Changes tab lists them.
        #expect(summary.changedFiles == 4)
        let status = try await git.status(in: repo)
        #expect(status.changedFiles == summary.changedFiles)
        #expect(status.unstaged.count { $0.kind == .untracked } == 2)
    }

    // MARK: Switching branches

    @Test func switchesToLocalAndNewBranches() async throws {
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)
        try await sh("branch", "other")

        try await git.switchBranch(to: .local("other"), in: repo)
        #expect(await git.currentBranch(in: repo) == "other")

        try await git.switchBranch(to: .new("feat/fresh", base: "main"), in: repo)
        #expect(await git.currentBranch(in: repo) == "feat/fresh")

        await #expect(throws: GitError.self) {
            try await git.switchBranch(to: .local("does-not-exist"), in: repo)
        }
        #expect(await git.currentBranch(in: repo) == "feat/fresh")
    }

    @Test func switchCarriesChangesAlongButRefusesToOverwriteThem() async throws {
        try write("a.txt", "a\n")
        try write("b.txt", "b\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)
        try await sh("switch", "-q", "-c", "other")
        try write("a.txt", "theirs\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "change a", in: repo)
        try await sh("switch", "-q", "main")

        try write("b.txt", "carried\n")
        try await git.switchBranch(to: .local("other"), in: repo)
        #expect(await git.currentBranch(in: repo) == "other")
        #expect(try String(contentsOf: repo.appending(path: "b.txt"), encoding: .utf8) == "carried\n")
        try await sh("switch", "-q", "main")

        try write("a.txt", "mine\n")
        do {
            try await git.switchBranch(to: .local("other"), in: repo)
            Issue.record("expected a conflicting switch to be refused")
        } catch let error as GitError {
            #expect(error.message.contains("a.txt"))
            #expect(!error.message.contains("Aborting"))
            #expect(!error.message.hasPrefix("error:"))
        }
        #expect(await git.currentBranch(in: repo) == "main")
        #expect(try String(contentsOf: repo.appending(path: "a.txt"), encoding: .utf8) == "mine\n")
    }

    @Test func listsRemoteBranchesAndTracksOne() async throws {
        let remote = try await makeBareRemote()
        try await sh("remote", "add", "origin", remote.path)
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)
        try await git.push(in: repo)

        let other = try await makeOtherClone(of: remote)
        try await run(["-C", other.path, "switch", "-q", "-c", "feature"])
        try "x\n".write(to: other.appending(path: "feature.txt"), atomically: true, encoding: .utf8)
        try await run(["-C", other.path, "add", "-A"])
        try await run(["-C", other.path, "commit", "-q", "-m", "feature"])
        try await run(["-C", other.path, "push", "-q", "-u", "origin", "feature"])
        try await git.fetch(in: repo)
        try await sh("remote", "set-head", "origin", "main")

        #expect(try await git.remoteBranches(in: repo).sorted() == ["origin/feature", "origin/main"])

        try await git.switchBranch(to: .remote("origin/feature"), in: repo)
        let summary = try await git.summary(in: repo)
        #expect(summary.branch == "feature")
        #expect(summary.upstream == "origin/feature")
    }

    @Test func remoteDefaultBranchFallsBackWithoutOriginHead() async throws {
        #expect(await git.remoteDefaultBranch(in: repo) == nil)

        let remote = try await makeBareRemote()
        try await sh("remote", "add", "origin", remote.path)
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)
        try await git.push(in: repo)
        // `remote add` leaves origin/HEAD unset, so this is the main/master guess.
        #expect(await git.remoteDefaultBranch(in: repo) == "origin/main")

        try await sh("branch", "trunk")
        try await sh("push", "-q", "origin", "trunk")
        try await sh("remote", "set-head", "origin", "trunk")
        #expect(await git.remoteDefaultBranch(in: repo) == "origin/trunk")
    }

    @Test func remoteTrackingBranchSplitsOnlyRemoteRefs() async throws {
        let remote = try await makeBareRemote()
        try await sh("remote", "add", "origin", remote.path)
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)
        try await sh("branch", "feature/x")
        try await sh("push", "-q", "origin", "main", "feature/x")
        try await git.fetch(in: repo)

        let tracking = await git.remoteTrackingBranch("origin/feature/x", in: repo)
        #expect(tracking?.remote == "origin")
        #expect(tracking?.branch == "feature/x")
        #expect(await git.remoteTrackingBranch("main", in: repo) == nil)
        #expect(await git.remoteTrackingBranch("origin/missing", in: repo) == nil)
    }

    @Test func worktreeFromFetchedRemoteBaseHasNoUpstream() async throws {
        let remote = try await makeBareRemote()
        try await sh("remote", "add", "origin", remote.path)
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)
        try await git.push(in: repo)
        try await commitInOther(try await makeOtherClone(of: remote), "theirs.txt")

        try await git.fetch(branch: "main", from: "origin", in: repo)
        let wt = base.appending(path: "wt")
        try await git.addWorktree(repository: repo, path: wt, branch: "task", createBranch: true, base: "origin/main")

        #expect(FileManager.default.fileExists(atPath: wt.appending(path: "theirs.txt").path))
        let summary = try await git.summary(in: wt)
        #expect(summary.branch == "task")
        #expect(summary.upstream == nil)
    }

    @Test func fetchingAnUnreachableRemoteThrows() async throws {
        try await sh("remote", "add", "origin", base.appending(path: "nowhere.git").path)
        await #expect(throws: GitError.self) {
            try await self.git.fetch(branch: "main", from: "origin", in: self.repo)
        }
    }

    @Test func ownSSHOptionsGiveWayToTheUsersCommand() {
        let ours = GitClient.sshEnvironment(batchMode: true, inherited: [:], configuredCommand: nil)
        #expect(ours["GIT_SSH_COMMAND"]?.hasPrefix("ssh -o BatchMode=yes -o ConnectTimeout=") == true)
        #expect(GitClient.sshEnvironment(batchMode: false, inherited: ["PATH": "/usr/bin"], configuredCommand: "")["GIT_SSH_COMMAND"]?.contains("BatchMode") == false)

        // git would run ours instead of any of these, and with it another key or account.
        #expect(GitClient.sshEnvironment(batchMode: true, inherited: ["GIT_SSH_COMMAND": "ssh -i key"], configuredCommand: nil).isEmpty)
        #expect(GitClient.sshEnvironment(batchMode: true, inherited: ["GIT_SSH": "/usr/local/bin/ssh"], configuredCommand: nil).isEmpty)
        #expect(GitClient.sshEnvironment(batchMode: false, inherited: [:], configuredCommand: "ssh -i ~/.ssh/work_key").isEmpty)
    }

    @Test func pushAndFetchRunTheConfiguredSSHCommand() async throws {
        // Stands in for `ssh -i ~/.ssh/work_key`: notes that it was the one git ran, then fails.
        let marker = base.appending(path: "ssh-ran")
        let script = base.appending(path: "work-ssh")
        try "#!/bin/sh\necho \"$@\" >> '\(marker.path)'\nexit 1\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try await sh("config", "core.sshCommand", script.path)
        try await sh("remote", "add", "origin", "ssh://git@example.invalid/repo.git")
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)

        await #expect(throws: GitError.self) { try await self.git.push(in: self.repo) }
        #expect(try String(contentsOf: marker, encoding: .utf8).contains("git-receive-pack"))

        try FileManager.default.removeItem(at: marker)
        await #expect(throws: GitError.self) { try await self.git.fetch(in: self.repo) }
        #expect(try String(contentsOf: marker, encoding: .utf8).contains("git-upload-pack"))

        try FileManager.default.removeItem(at: marker)
        await #expect(throws: GitError.self) { try await self.git.fetch(branch: "main", from: "origin", in: self.repo) }
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    // MARK: Helpers

    /// A second clone of the remote, standing in for a teammate who pushes.
    private func makeOtherClone(of remote: URL) async throws -> URL {
        let other = base.appending(path: "other")
        try await run(["clone", "-q", remote.path, other.path])
        try await run(["-C", other.path, "config", "user.name", "Other"])
        try await run(["-C", other.path, "config", "user.email", "other@example.invalid"])
        try await run(["-C", other.path, "config", "commit.gpgsign", "false"])
        return other
    }

    private func commitInOther(_ other: URL, _ file: String) async throws {
        try "x\n".write(to: other.appending(path: file), atomically: true, encoding: .utf8)
        try await run(["-C", other.path, "add", "-A"])
        try await run(["-C", other.path, "commit", "-q", "-m", file])
        try await run(["-C", other.path, "push", "-q"])
    }

    @Test func fetchThenPullFastForwards() async throws {
        let remote = try await makeBareRemote()
        try await sh("remote", "add", "origin", remote.path)
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)
        try await git.push(in: repo)

        let other = try await makeOtherClone(of: remote)
        try await commitInOther(other, "b.txt")

        #expect(try await git.summary(in: repo).behind == 0)
        try await git.fetch(in: repo)
        #expect(try await git.summary(in: repo).behind == 1)

        try await git.pull(in: repo)
        let after = try await git.summary(in: repo)
        #expect(after.behind == 0 && after.ahead == 0)
        #expect(FileManager.default.fileExists(atPath: repo.appending(path: "b.txt").path))
    }

    /// The app's own fetch and the user's run at the same time when someone comes back to the app and
    /// clicks Pull. Both see the old ref, and only one of them can move it.
    @Test func fetchesAtTheSameTimeAllWork() async throws {
        let remote = try await makeBareRemote()
        try await sh("remote", "add", "origin", remote.path)
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)
        try await git.push(in: repo)
        let other = try await makeOtherClone(of: remote)
        try await commitInOther(other, "b.txt")
        let slow = base.appending(path: "slow-upload-pack")
        try "#!/bin/sh\nsleep 0.3\nexec git-upload-pack \"$@\"\n".write(to: slow, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slow.path)
        try await sh("config", "remote.origin.uploadpack", slow.path)

        let own = Task { [git, repo] in try await git.fetch(in: repo) }
        let asked = Task { [git, repo] in try await git.fetch(in: repo, userInitiated: true) }
        try await own.value
        try await asked.value
        #expect(try await git.summary(in: repo).behind == 1)
    }

    @Test func onlyALostRaceForARefIsTriedAgain() async throws {
        let moved = "error: cannot lock ref 'refs/remotes/origin/main': is at c1cc42b1 but expected 02a48bbd\n"
        let held = "error: cannot lock ref 'refs/remotes/origin/main': Unable to create '/r/.git/refs/remotes/origin/main.lock': File exists.\n"
        var answers = [moved, held, ""].map { GitProcess.Output(status: $0.isEmpty ? 0 : 1, stdout: "", stderr: $0) }
        #expect(try await GitProcess.retryingLostRefRace { answers.removeFirst() }.status == 0)
        #expect(answers.isEmpty)

        for (message, attempts) in [("fatal: could not read from remote repository\n", 1), (held, 4)] {
            var count = 0
            let output = try await GitProcess.retryingLostRefRace {
                count += 1
                return GitProcess.Output(status: 128, stdout: "", stderr: message)
            }
            #expect(output.status == 128)
            #expect(count == attempts)
        }
    }

    @Test func pullRefusesDivergedBranch() async throws {
        let remote = try await makeBareRemote()
        try await sh("remote", "add", "origin", remote.path)
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)
        try await git.push(in: repo)

        try await commitInOther(try await makeOtherClone(of: remote), "theirs.txt")
        try write("mine.txt", "m\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "mine", in: repo)

        do {
            try await git.pull(in: repo)
            Issue.record("expected a diverged branch to be refused")
        } catch let error as GitError {
            #expect(error.message.contains("diverged"))
        }
        #expect(try await shOutput("log", "-1", "--format=%s") == "mine")
    }

    @Test func pullWithoutUpstreamExplains() async throws {
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)
        do {
            try await git.pull(in: repo)
            Issue.record("expected a branch without upstream to be refused")
        } catch let error as GitError {
            #expect(error.message.contains("no upstream"))
        }
    }

    /// A branch pushed to `origin`, whose remote branch is then deleted the way merging its pull
    /// request does. The local tracking ref is still there until a fetch prunes it.
    private func makeBranchDeletedOnTheRemote() async throws -> URL {
        let remote = try await makeBareRemote()
        try await sh("remote", "add", "origin", remote.path)
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "one", in: repo)
        try await git.push(in: repo)
        try await sh("switch", "-q", "-c", "feature")
        try write("b.txt", "b\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "two", in: repo)
        try await git.push(in: repo)
        #expect(try await git.summary(in: repo).upstream == "origin/feature")
        try await run(["--git-dir", remote.path, "branch", "-D", "feature"])
        return remote
    }

    @Test func aPrunedUpstreamIsGoneAndPushPublishesTheBranchAgain() async throws {
        let remote = try await makeBranchDeletedOnTheRemote()
        // What the app's own background fetch does.
        try await git.fetch(in: repo)

        let summary = try await git.summary(in: repo)
        #expect(summary.upstream == nil)
        #expect(summary.goneUpstream == "origin/feature")
        #expect(summary.ahead == 0 && summary.behind == 0)
        #expect(try await git.status(in: repo).goneUpstream == "origin/feature")

        do {
            try await git.pull(in: repo)
            Issue.record("expected a pull from a deleted upstream to be refused")
        } catch let error as GitError {
            #expect(error.message.contains("origin/feature no longer exists"))
        }

        try await git.push(in: repo)
        let after = try await git.summary(in: repo)
        #expect(after.upstream == "origin/feature")
        #expect(after.goneUpstream == nil)
        #expect(try await shOutput("--git-dir", remote.path, "rev-list", "--count", "feature", dir: false) == "2")
    }

    @Test func pullSaysSoWhenItsOwnFetchFindsTheUpstreamDeleted() async throws {
        _ = try await makeBranchDeletedOnTheRemote()
        // Nothing has pruned yet, so the branch still looks published and up to date.
        #expect(try await git.summary(in: repo).upstream == "origin/feature")
        do {
            try await git.pull(in: repo)
            Issue.record("expected the pull to report the deleted upstream")
        } catch let error as GitError {
            #expect(error.message.contains("origin/feature no longer exists"))
        }
    }

    @Test func aGoneUpstreamOnAnotherRemoteIsPublishedBackThere() async throws {
        let remote = try await makeBareRemote()
        let other = base.appending(path: "fork.git")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try await run(["init", "-q", "--bare", "-b", "main", other.path])
        try await sh("remote", "add", "origin", remote.path)
        try await sh("remote", "add", "fork", other.path)
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "one", in: repo)
        // The fork keeps another branch, as a remote does whose branch was merged and deleted.
        try await sh("push", "-q", "fork", "main:elsewhere")
        try await sh("push", "-q", "-u", "fork", "main")
        try await run(["--git-dir", other.path, "symbolic-ref", "HEAD", "refs/heads/elsewhere"])
        try await run(["--git-dir", other.path, "branch", "-D", "main"])
        try await git.fetch(in: repo)
        #expect(try await git.summary(in: repo).goneUpstream == "fork/main")

        try await git.push(in: repo)
        #expect(try await git.summary(in: repo).upstream == "fork/main")
    }

    @Test func anUpstreamThatWasNeverThereIsPendingNotGone() async throws {
        // What cloning a repository without commits leaves: an upstream in the config and
        // nothing on the remote for it to name.
        let remote = try await makeBareRemote()
        try FileManager.default.removeItem(at: repo)
        try await run(["clone", "-q", remote.path, repo.path])
        try await sh("config", "user.name", "GitKit Tests")
        try await sh("config", "user.email", "tests@example.invalid")
        try await sh("config", "commit.gpgsign", "false")

        let unborn = try await git.status(in: repo)
        #expect(unborn.upstream == nil)
        #expect(unborn.goneUpstream == nil)
        #expect(unborn.pendingUpstream == "origin/main")

        // With a commit status prints the same lines as for a deleted upstream. The remote
        // having no branch at all is what tells them apart.
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)
        let summary = try await git.summary(in: repo)
        #expect(summary.upstream == nil)
        #expect(summary.goneUpstream == nil)
        #expect(summary.pendingUpstream == "origin/main")
        #expect(try await git.status(in: repo).pendingUpstream == "origin/main")
        do {
            try await git.pull(in: repo)
            Issue.record("expected a pull without an upstream to be refused")
        } catch let error as GitError {
            #expect(error.message.contains("origin/main doesn't exist yet"))
        }

        try await git.push(in: repo)
        let published = try await git.summary(in: repo)
        #expect(published.upstream == "origin/main")
        #expect(published.pendingUpstream == nil)
    }

    @Test func aRemoteBranchIsSplitAtTheRemotesOwnName() async throws {
        let remote = try await makeBareRemote()
        try await sh("remote", "add", "team/mirror", remote.path)
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)
        try await sh("push", "-q", "team/mirror", "main:feature/x")
        try await sh("fetch", "-q", "team/mirror")

        // Cut at the first slash this would be a remote "team", which does not exist.
        let tracking = await git.remoteTrackingBranch("team/mirror/feature/x", in: repo)
        #expect(tracking?.remote == "team/mirror")
        #expect(tracking?.branch == "feature/x")
    }

    @Test func aFetchWithATimeoutGivesUpOnARemoteThatNeverAnswers() async throws {
        // Stands in for a connection that hangs: an ssh that accepts the call and says nothing.
        let script = base.appending(path: "silent-ssh")
        try "#!/bin/sh\nexec sleep 300\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try await sh("config", "core.sshCommand", script.path)
        try await sh("remote", "add", "origin", "ssh://git@example.invalid/repo.git")

        let clock = ContinuousClock()
        let start = clock.now
        do {
            try await git.fetch(branch: "main", from: "origin", in: repo, timeout: .milliseconds(300))
            Issue.record("expected the fetch to be given up")
        } catch let error as GitError {
            #expect(error.message.contains("took too long"))
        }
        // Well short of the 300 seconds the remote stays silent, with room for a busy runner.
        #expect(clock.now - start < .seconds(120))

        // A remote that answers in time is fetched as without a timeout.
        let remote = try await makeBareRemote()
        try await sh("config", "--unset", "core.sshCommand")
        try await sh("remote", "set-url", "origin", remote.path)
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "first", in: repo)
        try await git.push(in: repo)
        try await git.fetch(branch: "main", from: "origin", in: repo, timeout: .seconds(60))
    }

    @Test func publishGoesToOriginOrTheOnlyRemote() async throws {
        #expect(GitClient.publishRemote(among: []) == nil)
        #expect(GitClient.publishRemote(among: ["origin"]) == "origin")
        #expect(GitClient.publishRemote(among: ["upstream", "origin"]) == "origin")
        #expect(GitClient.publishRemote(among: ["github"]) == "github")
        // Two remotes and no origin: picking one would be a guess.
        #expect(GitClient.publishRemote(among: ["github", "gitlab"]) == nil)
        // Unless the branch was on one of them before.
        #expect(GitClient.publishRemote(among: ["github", "gitlab"], goneUpstream: "gitlab/feature") == "gitlab")
        #expect(GitClient.publishRemote(among: ["team", "team/mirror"], goneUpstream: "team/mirror/feature") == "team/mirror")
        #expect(GitClient.publishRemote(among: ["origin", "fork"], goneUpstream: "removed/feature") == "origin")

        let remote = try await makeBareRemote()
        try await sh("remote", "add", "github", remote.path)
        #expect(await git.remoteNames(in: repo) == ["github"])
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "one", in: repo)
        try await git.push(in: repo)
        #expect(try await git.summary(in: repo).upstream == "github/main")

        try await sh("remote", "add", "gitlab", remote.path)
        try await sh("switch", "-q", "-c", "second")
        do {
            try await git.push(in: repo)
            Issue.record("expected a publish with two remotes and no origin to be refused")
        } catch let error as GitError {
            #expect(error.message.contains("named origin"))
        }
    }

    @Test func aBranchStartedFromTheRemotesMainIsPublishedUnderItsOwnName() async throws {
        let remote = try await makeBareRemote()
        try await sh("remote", "add", "origin", remote.path)
        try write("a.txt", "a\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "one", in: repo)
        try await git.push(in: repo)
        #expect(try await !git.status(in: repo).upstreamIsBase)

        try await sh("switch", "-q", "-c", "feature", "origin/main")
        try write("a.txt", "b\n")
        try await git.stageAll(in: repo)
        try await git.commit(message: "two", in: repo)
        let status = try await git.status(in: repo)
        #expect(status.upstream == "origin/main")
        #expect(status.ahead == 1)
        #expect(status.upstreamIsBase)
        #expect(GitPushExpectation(status) == GitPushExpectation(branch: "feature", upstream: nil))
        try await git.push(in: repo)
        let published = try await git.status(in: repo)
        #expect(published.publishedUpstream == "origin/feature")
        #expect(try await run(["-C", remote.path, "log", "-1", "--format=%s", "main"]) == "one")

        // Not for someone who set git up to push it all the same.
        try await sh("branch", "-q", "-u", "origin/main")
        #expect(try await git.status(in: repo).upstreamIsBase)
        for setting in ["upstream", "current"] {
            try await sh("config", "push.default", setting)
            #expect(try await !git.status(in: repo).upstreamIsBase)
        }
        try await sh("config", "--unset", "push.default")
        try await sh("remote", "add", "fork", remote.path)
        try await sh("config", "remote.pushDefault", "fork")
        #expect(try await !git.status(in: repo).upstreamIsBase)
        // A local branch as upstream is a base whatever the settings.
        try await sh("config", "--unset", "remote.pushDefault")
        try await sh("config", "push.default", "upstream")
        try await sh("branch", "-q", "-u", "main")
        #expect(try await git.status(in: repo).upstreamIsBase)
    }

    private func makeBareRemote() async throws -> URL {
        let remote = base.appending(path: "remote.git")
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        try await run(["init", "-q", "--bare", "-b", "main", remote.path])
        return remote
    }

    private func write(_ path: String, _ contents: String) throws {
        let url = repo.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    private func sh(_ arguments: String...) async throws {
        try await run(["-C", repo.path] + arguments)
    }

    private func shOutput(_ arguments: String..., dir: Bool = true) async throws -> String {
        try await run((dir ? ["-C", repo.path] : []) + arguments)
    }

    @discardableResult
    private func run(_ arguments: [String]) async throws -> String {
        let result = try await runProcess(URL(filePath: "/usr/bin/git"), arguments)
        guard result.status == 0 else {
            throw GitError(message: "git \(arguments.joined(separator: " ")) failed")
        }
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
    }
}
