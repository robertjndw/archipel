import Foundation
import Synchronization
import Testing
import TestSupport
@testable import GitKit

@MainActor
final class GitWorktreeStateTests {
    let repo: URL

    init() async throws {
        let temp = realpath(FileManager.default.temporaryDirectory.path, nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
        repo = URL(filePath: temp).appending(path: "GitWorktreeStateTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await git("init", "-q", "-b", "main")
        try await git("config", "user.name", "GitKit Tests")
        try await git("config", "user.email", "tests@example.invalid")
        try await git("config", "commit.gpgsign", "false")
        try "a\n".write(to: repo.appending(path: "a.txt"), atomically: true, encoding: .utf8)
        try await git("add", "-A")
        try await git("commit", "-q", "-m", "first")
    }

    deinit {
        try? FileManager.default.removeItem(at: repo)
    }

    @Test func onlyOneOperationRunsAtATime() {
        let state = GitWorktreeState(root: repo)
        #expect(state.begin(.push))
        // Whether the second one comes from the tab or a menu, it does not start.
        #expect(!state.begin(.push))
        #expect(!state.begin(.commit))
        #expect(!state.syncState.canPush(from: .command))
        // Only the operation that is running can end it.
        state.end(.fetch)
        #expect(state.operation == .push)
        state.end(.push)
        #expect(state.operation == nil)
        #expect(state.begin(.pull))
    }

    @Test func theSummaryIsTheStatusCounted() async throws {
        try FileManager.default.createDirectory(at: repo.appending(path: "new"), withIntermediateDirectories: true)
        for name in ["one", "two", "three"] {
            try name.write(to: repo.appending(path: "new/\(name).txt"), atomically: true, encoding: .utf8)
        }
        try "a2\n".write(to: repo.appending(path: "a.txt"), atomically: true, encoding: .utf8)
        let state = GitWorktreeState(root: repo)
        await state.refresh()
        #expect(state.status?.unstaged.count == 4)
        #expect(state.summary?.changedFiles == 4)
        #expect(state.summary?.branch == "main")
    }

    @Test func aReadThatStartedBeforeABranchSwitchIsDropped() async throws {
        // Holds `git status` up for a moment, long enough to switch branches under it. A failing
        // monitor only makes git look at every file itself.
        // The marker says git is inside the status call, which a fixed wait cannot promise while
        // other tests keep the main actor and git busy.
        let monitor = repo.appending(path: ".git/slow-monitor")
        let marker = repo.appending(path: ".git/monitor-ran")
        try "#!/bin/sh\ntouch '\(marker.path)'\nsleep 1\nexit 1\n".write(to: monitor, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: monitor.path)
        try await git("config", "core.fsmonitor", monitor.path)

        let state = GitWorktreeState(root: repo)
        let early = Task { await state.refresh() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await git("switch", "-q", "-c", "other")
        state.invalidatePendingReads()
        await early.value
        #expect(state.status == nil)

        await state.refresh()
        #expect(state.status?.branch == "other")
    }

    @Test func heldReadsKeepWhatIsShownUntilReleased() async throws {
        let state = GitWorktreeState(root: repo)
        await state.refresh()
        #expect(state.summary?.changedFiles == 0)

        // Like a folder that git is partway through deleting.
        state.holdReads()
        try FileManager.default.removeItem(at: repo.appending(path: "a.txt"))
        await state.refresh()
        #expect(state.summary?.changedFiles == 0)

        state.releaseReads()
        await state.refresh()
        #expect(state.summary?.changedFiles == 1)
    }

    @Test func readsAskedForWhileOneRunsAreServedByTheNextOne() async throws {
        let state = GitWorktreeState(root: repo)
        async let first: Void = state.refresh()
        async let second: Void = state.refresh(GitRefreshRequest(readsRemotes: true))
        _ = await (first, second)
        #expect(state.status?.branch == "main")
        #expect(state.remotes == [])
    }

    @Test func aFolderThatIsNotARepositorySaysSo() async throws {
        let outside = URL(filePath: NSTemporaryDirectory()).appending(path: "GitWorktreeStateTests-plain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        let state = GitWorktreeState(root: outside)
        await state.refresh()
        #expect(state.status == nil)
        #expect(state.isRepository == false)
        #expect(state.refreshError == nil)
    }

    @Test func theLookupGoesThroughTheInjectedCodeHost() async throws {
        try await git("remote", "add", "origin", "https://example.invalid/o/r.git")
        let pullRequest = GitPullRequest(
            number: 7, url: URL(string: "https://example.invalid/o/r/pull/7")!, title: "Stub", state: .open, isDraft: false,
            checks: [CICheck(name: "build", status: .pending)]
        )
        let host = StubCodeHost(pullRequest: pullRequest)
        let environment = GitStateEnvironment(looksUpPullRequests: { true }, codeHost: { _ in host })
        let state = GitWorktreeState(root: repo, environment: environment)
        await state.refresh(GitRefreshRequest(pullRequestAge: .zero))
        // The lookup runs after the refresh has landed.
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while state.pullRequestLookup == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.pullRequest == pullRequest)
        #expect(state.pullRequestLookup?.answer == .found(checksPending: true))
        #expect(host.folders.withLock { $0 } == [repo])
        #expect(await state.codeHost()?.kind == .gitHub)
    }

    @Test func aMissingCodeHostMeansNoPullRequest() async throws {
        try await git("remote", "add", "origin", "https://example.invalid/o/r.git")
        let environment = GitStateEnvironment(looksUpPullRequests: { true }, codeHost: { _ in nil })
        let state = GitWorktreeState(root: repo, environment: environment)
        await state.refresh(GitRefreshRequest(pullRequestAge: .zero))
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while state.pullRequestLookup == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.pullRequest == nil)
        #expect(state.pullRequestLookup?.answer == .failed(repeatedly: false))
        #expect(await state.codeHost() == nil)
    }

    @discardableResult
    private func git(_ arguments: String...) async throws -> String {
        let result = try await runProcess(URL(filePath: "/usr/bin/git"), ["-C", repo.path] + arguments)
        guard result.status == 0 else { throw GitError(message: "git \(arguments.joined(separator: " ")) failed") }
        return result.text
    }
}

private final class StubCodeHost: CodeHost {
    let pullRequest: GitPullRequest?
    let folders = Mutex<[URL]>([])

    init(pullRequest: GitPullRequest?) {
        self.pullRequest = pullRequest
    }

    var kind: CodeHostKind { .gitHub }

    func changeRequest(in folder: URL) async throws -> GitPullRequest? {
        folders.withLock { $0.append(folder) }
        return pullRequest
    }

    func failedLog(of check: CICheck, in folder: URL) async throws -> String? { nil }
    func fullLogCommand(for check: CICheck) -> String? { nil }
    func unresolvedReviewThreads(of request: GitPullRequest, in folder: URL) async throws -> [ReviewThread] { [] }
    func resolveReviewThread(_ thread: ReviewThread, of request: GitPullRequest, in folder: URL) async throws {}
}
