import Foundation
import Synchronization
import Testing
import TestSupport
@testable import GitKit

/// Commands that meet another git's lock, and commands somebody no longer wants to wait for.
@Suite(.aFewAtATime) final class GitStoppingTests: Sendable {
    let base: URL
    let repo: URL
    let git = GitClient()

    init() async throws {
        let temp = realpath(FileManager.default.temporaryDirectory.path, nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
        base = URL(filePath: temp).appending(path: "GitStoppingTests-\(UUID().uuidString)")
        repo = base.appending(path: "repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await sh("init", "-q", "-b", "main")
        try await sh("config", "user.name", "GitKit Tests")
        try await sh("config", "user.email", "tests@example.invalid")
        try await sh("config", "commit.gpgsign", "false")
        try await sh("config", "core.hooksPath", ".git/hooks")
        try write("a.txt", "a\n")
        try await sh("add", "-A")
        try await sh("commit", "-q", "-m", "first")
        try write("a.txt", "b\n")
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    private var lock: URL { repo.appending(path: ".git/index.lock") }

    // MARK: The index lock

    @Test func aStageWaitsForAnotherGitToFinish() async throws {
        try Data().write(to: lock)
        let stage = Task { try await GitProcess.$indexLockPatience.withValue(.seconds(120)) { try await git.stage(["a.txt"], in: repo) } }
        try await Task.sleep(for: .milliseconds(300))
        try FileManager.default.removeItem(at: lock)
        try await stage.value
        #expect(try await git.status(in: repo).staged.map(\.path) == ["a.txt"])
    }

    @Test func aLockThatStaysIsExplained() async throws {
        try Data().write(to: lock)
        await #expect {
            try await git.stage(["a.txt"], in: repo)
        } throws: {
            $0.localizedDescription.hasPrefix("Another git command is using this worktree.") && $0.localizedDescription.contains(self.lock.path)
        }
        try FileManager.default.removeItem(at: lock)
        #expect(try await git.status(in: repo).staged.isEmpty)
    }

    @Test func aFastForwardWaitsForAnotherGitToFinish() async throws {
        try await sh("commit", "-q", "-am", "second")
        try await sh("branch", "next")
        try await sh("reset", "-q", "--hard", "HEAD~")
        try Data().write(to: lock)
        let merge = Task {
            try await GitProcess.$indexLockPatience.withValue(.seconds(120)) {
                try await GitProcess.run(["merge", "--ff-only", "next"], in: repo, readOnly: false)
            }
        }
        try await Task.sleep(for: .milliseconds(300))
        try FileManager.default.removeItem(at: lock)
        #expect(try await merge.value.status == 0)
        #expect(try await sh("log", "-1", "--format=%s") == "second")
    }

    @Test func onlyALockThatKeptGitFromStartingIsTriedAgain() async throws {
        let locked = "fatal: Unable to create '/r/.git/index.lock': File exists.\n"
        var answers = [128, 128, 0].map { GitProcess.Output(status: $0, stdout: "", stderr: $0 == 0 ? "" : locked) }
        let output = try await GitProcess.$indexLockPatience.withValue(.seconds(120)) {
            try await GitProcess.retryingIndexLock { answers.removeFirst() }
        }
        #expect(output.status == 0)
        #expect(answers.isEmpty)
        // A hook whose own git ran into it has already done half of its work.
        var attempts = 0
        _ = try await GitProcess.retryingIndexLock {
            attempts += 1
            return GitProcess.Output(status: 1, stdout: "", stderr: locked)
        }
        #expect(attempts == 1)
    }

    // MARK: Stopping

    @Test func aStoppedCommitLeavesTheRepositoryAsItWas() async throws {
        // The sleep is a child of the hook, as a test suite would be.
        try hook("pre-commit", "echo 'Running tests'\nsleep 60 &\necho $! > ../child\nwait")
        try await git.stage(["a.txt"], in: repo)
        let lines = Mutex<[GitRelayProgress]>([])
        let commit = Task { [git, repo] in try await git.commit(message: "second", in: repo) { line in lines.withLock { $0.append(line) } } }
        let child = try #require(try await pid(in: "child"))
        try await eventually { lines.withLock { $0.last } == .output("Running tests") }
        commit.cancel()
        await #expect(throws: CancellationError.self) { try await commit.value }

        #expect(!FileManager.default.fileExists(atPath: lock.path))
        #expect(try await sh("log", "--format=%s") == "first")
        #expect(try await git.status(in: repo).staged.map(\.path) == ["a.txt"])
        // A background job of a shell ignores the interrupt, and is ended all the same.
        try await eventually { kill(child, 0) != 0 }
        // And the next one works.
        try FileManager.default.removeItem(at: repo.appending(path: ".git/hooks/pre-commit"))
        try await git.commit(message: "second", in: repo)
        #expect(try await sh("log", "-1", "--format=%s") == "second")
    }

    @Test func aHookPutsUnstagedChangesBackBeforeTheStopIsOver() async throws {
        try await git.stage(["a.txt"], in: repo)
        try write("a.txt", "b\nunstaged\n")
        // As pre-commit does it. Git is long gone by the time the file is back.
        // What it runs says that it is there: an interrupt while a shell still starts something is lost.
        // The shell copies by itself: a busy machine can take seconds to start `cp`, and after 15 the
        // hook is ended for good.
        try hook("pre-commit", """
        cp a.txt ../kept
        git show :a.txt > a.txt
        trap 'sleep 2; while IFS= read -r line; do echo "$line"; done < ../kept > a.txt; exit 1' INT
        sh -c 'echo $$ > ../child; exec sleep 60'
        """)
        let commit = Task { [git, repo] in try await git.commit(message: "second", in: repo) }
        _ = try await pid(in: "child")
        #expect(try contents("a.txt") == "b\n")
        commit.cancel()
        await #expect(throws: CancellationError.self) { try await commit.value }
        #expect(try contents("a.txt") == "b\nunstaged\n")
        #expect(try await git.status(in: repo).staged.map(\.path) == ["a.txt"])
    }

    @Test func aCommitThatWasAlreadyMadeIsNotCalledStopped() async throws {
        try hook("post-commit", "echo $$ > ../child\nexec sleep 60")
        try await git.stage(["a.txt"], in: repo)
        let commit = Task { [git, repo] in try await git.commit(message: "second", in: repo) }
        _ = try await pid(in: "child")
        commit.cancel()
        try await commit.value
        #expect(try await sh("log", "-1", "--format=%s") == "second")
    }

    @MainActor @Test func aPushInItsHookCanBeStopped() async throws {
        let remote = base.appending(path: "remote.git")
        try await sh("init", "-q", "--bare", remote.path)
        try await sh("remote", "add", "origin", remote.path)
        try hook("pre-push", "echo checking >&2\necho $$ > ../child\nexec sleep 60")
        let state = GitWorktreeState(root: repo)
        #expect(state.begin(.push))
        let push = Task { [git, repo] in try await state.runTransfer(showingAfter: .zero) { try await git.push(in: repo, progress: $0) } }
        _ = try await pid(in: "child")
        try await waitUntil("the hook's line shows", timeout: .seconds(90)) { state.transfer?.output == "checking" }
        #expect(state.transfer?.title == "Pushing")
        state.stopTransfer()
        await #expect(throws: CancellationError.self) { try await push.value }
        #expect(state.transfer == nil)
        #expect(try await sh("ls-remote", "origin") == "")
        #expect(try await git.status(in: repo).upstream == nil)
    }

    // MARK: What a hook prints

    @Test func theLastLineOfAHookIsReadableText() {
        var output = GitOutputLine()
        #expect(output.feed(Data("\u{1B}[32mLinting\u{1B}[0m\nTest".utf8)) == "Test")
        #expect(output.feed(Data("ing 1/3".utf8)) == "Testing 1/3")
        #expect(output.feed(Data("\rTesting 2/3\r".utf8)) == "Testing 2/3")
        #expect(output.feed(Data("\n\n".utf8)) == nil)
        #expect(output.feed(Data("done\u{1B}[".utf8)) == "done")
    }

    // MARK: Helpers

    private func pid(in name: String) async throws -> pid_t? {
        let file = base.appending(path: name)
        try await eventually { (try? String(contentsOf: file, encoding: .utf8))?.hasSuffix("\n") == true }
        return pid_t(try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(90)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw GitError(message: "nothing happened") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func hook(_ name: String, _ script: String) throws {
        let file = repo.appending(path: ".git/hooks/\(name)")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\n\(script)\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    private func write(_ path: String, _ contents: String) throws {
        try contents.write(to: repo.appending(path: path), atomically: true, encoding: .utf8)
    }

    private func contents(_ path: String) throws -> String {
        try String(contentsOf: repo.appending(path: path), encoding: .utf8)
    }

    @discardableResult
    private func sh(_ arguments: String...) async throws -> String {
        let result = try await runProcess(URL(filePath: "/usr/bin/git"), ["-C", repo.path] + arguments)
        guard result.status == 0 else { throw GitError(message: "git \(arguments.joined(separator: " ")) failed") }
        return result.text
    }
}
