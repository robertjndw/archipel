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
        // Holds `git status` up until the branch is switched under it, or the test's folder is gone.
        // A failing monitor only makes git look at every file itself.
        // The marker says git is inside the status call, which a fixed wait cannot promise while
        // other tests keep the main actor and git busy.
        let monitor = repo.appending(path: ".git/slow-monitor")
        let marker = repo.appending(path: ".git/monitor-ran")
        let release = repo.appending(path: ".git/monitor-release")
        try """
        #!/bin/sh
        touch '\(marker.path)'
        while [ -e '\(marker.path)' ] && [ ! -e '\(release.path)' ]; do sleep 0.05; done
        exit 1

        """.write(to: monitor, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: monitor.path)
        try await git("config", "core.fsmonitor", monitor.path)

        let state = GitWorktreeState(root: repo)
        let early = Task { await state.refresh() }
        try await waitUntil("git status asks the monitor", timeout: .seconds(60)) { FileManager.default.fileExists(atPath: marker.path) }
        // Without the monitor, which would hold up the switch as well.
        try await git("-c", "core.fsmonitor=false", "switch", "-q", "-c", "other")
        state.invalidatePendingReads()
        try Data().write(to: release)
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
        #expect(!state.isBare)
        #expect(state.refreshError == nil)

        try await GitClient().run(["init", "-q", "--bare"], in: outside, readOnly: false)
        await state.refresh()
        #expect(state.isRepository == false)
        #expect(state.isBare)
    }

    @Test func turningLookupsOffForgetsThePullRequest() async throws {
        try await git("remote", "add", "origin", "https://example.invalid/o/r.git")
        let host = StubCodeHost(pullRequest: GitPullRequest(
            number: 7, url: URL(string: "https://example.invalid/o/r/pull/7")!, title: "Stub", state: .open, isDraft: false
        ))
        var isOn = true
        let state = GitWorktreeState(root: repo, environment: GitStateEnvironment(looksUpPullRequests: { isOn }, codeHost: { _ in host }))
        await state.refresh(GitRefreshRequest(pullRequestAge: .zero))
        try await waitUntil("the lookup is back", timeout: .seconds(90)) { state.pullRequestLookup != nil }
        isOn = false
        await state.refresh(GitRefreshRequest(pullRequestAge: .zero))
        #expect(state.pullRequestLookup == nil)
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
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while state.pullRequestLookup == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.pullRequest == pullRequest)
        #expect(state.pullRequestLookup?.answer == .found(isSettling: true))
        #expect(host.folders.withLock { $0 } == [repo])
        #expect(await state.codeHost()?.kind == .gitHub)
    }

    @Test func aMissingCodeHostMeansNoPullRequest() async throws {
        try await git("remote", "add", "origin", "https://example.invalid/o/r.git")
        let environment = GitStateEnvironment(looksUpPullRequests: { true }, codeHost: { _ in nil })
        let state = GitWorktreeState(root: repo, environment: environment)
        await state.refresh(GitRefreshRequest(pullRequestAge: .zero))
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while state.pullRequestLookup == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.pullRequest == nil)
        #expect(state.pullRequestLookup?.answer == .failed(repeatedly: false))
        #expect(await state.codeHost() == nil)
    }

    @Test func thePollDoesNotAskForTheRemotesEveryTime() async throws {
        let state = GitWorktreeState(root: repo)
        await state.refresh()
        #expect(state.remotes == [])
        try await git("remote", "add", "origin", "https://github.com/o/r.git")
        await state.refresh()
        #expect(state.remotes == [])
        // What a change to the config, which this was, asks for.
        await state.refresh(GitRefreshRequest(readsRemotes: true))
        #expect(state.remotes == ["origin"])
    }

    @Test func aFailedLookupKeepsThePullRequestAndSaysWhy() async throws {
        try await git("remote", "add", "origin", "https://github.com/o/r.git")
        let pullRequest = GitPullRequest(number: 7, url: URL(string: "https://github.com/o/r/pull/7")!, title: "Stub", state: .open, isDraft: false)
        let host = StubCodeHost(pullRequest: pullRequest)
        let state = GitWorktreeState(root: repo, environment: GitStateEnvironment(looksUpPullRequests: { true }, codeHost: { _ in host }))
        func lookUp(failing problem: CodeHostProblem?) async throws {
            host.problem.withLock { $0 = problem }
            let before = state.pullRequestLookup?.checkedAt
            await state.refresh(GitRefreshRequest(pullRequestAge: .zero))
            try await waitUntil("the lookup is back", timeout: .seconds(90)) { state.pullRequestLookup?.checkedAt != before }
        }
        // Nothing found so far: only what the user can put right is worth a line in the Changes tab.
        try await lookUp(failing: .failed("offline"))
        #expect(state.missingPullRequestProblem == nil)
        try await lookUp(failing: .signedOut)
        #expect(state.missingPullRequestProblem == .signedOut)

        try await lookUp(failing: nil)
        #expect(state.pullRequest == pullRequest)
        #expect(state.pullRequestProblem == nil)
        try await lookUp(failing: .signedOut)
        #expect(state.pullRequest == pullRequest)
        #expect(state.pullRequestProblem == .signedOut)
        #expect(state.missingPullRequestProblem == nil)

        // A network that is gone for a moment is not worth a word, one that stays away is.
        try await lookUp(failing: nil)
        try await lookUp(failing: .failed("offline"))
        #expect(state.pullRequestProblem == nil)
        try await lookUp(failing: .failed("offline"))
        #expect(state.pullRequestProblem == .failed("offline"))
    }

    @Test func aSignInIsNotAskedForInARepositoryElsewhere() {
        let lookup = PullRequestLookup(branch: "feature", pullRequest: nil, checkedAt: .now, failures: 1, problem: .signedOut)
        let status = GitStatus(branch: "feature", staged: [], unstaged: [], upstream: "origin/feature")
        func problem(_ url: String) -> CodeHostProblem? {
            GitWorktreeState.preview(root: repo, status: status, remoteURL: url, pullRequest: lookup).missingPullRequestProblem
        }
        #expect(problem("git@gitlab.com:o/r.git") == nil)
        #expect(problem("git@git.company.com:o/r.git") == nil)
        #expect(problem("/some/folder") == nil)
        #expect(problem("git@github.com:o/r.git") == .signedOut)
    }

    @Test func offersAPullRequestForAPublishedBranchWithoutOne() {
        func page(
            _ status: GitStatus, _ url: String = "git@github.com:o/r.git", found: GitPullRequest? = nil, problem: CodeHostProblem? = nil, isLookedUp: Bool = true
        ) -> String? {
            let lookup = PullRequestLookup(
                branch: status.branch ?? "", pullRequest: found, checkedAt: .now, failures: problem == nil ? 0 : 1, problem: problem
            )
            return GitWorktreeState.preview(root: repo, status: status, remoteURL: url, pullRequest: isLookedUp ? lookup : nil).newPullRequestURL?.absoluteString
        }
        let published = GitStatus(branch: "feat/x", staged: [], unstaged: [], upstream: "origin/feat/x")
        #expect(page(published) == "https://github.com/o/r/pull/new/feat/x")
        #expect(page(published, isLookedUp: false) == nil)
        #expect(page(published, found: GitPullRequest(number: 1, url: repo, title: "T", state: .open, isDraft: false)) == nil)
        #expect(page(GitStatus(branch: "feat/x", staged: [], unstaged: [])) == nil)
        #expect(page(GitStatus(branch: "feat/x", staged: [], unstaged: [], upstream: "origin/main", upstreamIsBase: true)) == nil)
        #expect(page(GitStatus(branch: "main", staged: [], unstaged: [], upstream: "origin/main")) == nil)
        // An unknown host is a GitHub Enterprise once gh has found its way there.
        #expect(page(published, "git@code.example.com:o/r.git") == "https://code.example.com/o/r/pull/new/feat/x")
        #expect(page(published, "git@code.example.com:o/r.git", problem: .notOnHost) == nil)
        #expect(page(published, "git@gitlab.com:o/r.git") == nil)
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
    let problem = Mutex<CodeHostProblem?>(nil)

    init(pullRequest: GitPullRequest?) {
        self.pullRequest = pullRequest
    }

    var kind: CodeHostKind { .gitHub }

    func changeRequest(in folder: URL) async throws -> GitPullRequest? {
        folders.withLock { $0.append(folder) }
        if let problem = problem.withLock({ $0 }) { throw problem }
        return pullRequest
    }

    func failedLog(of check: CICheck, in folder: URL) async throws -> String? { nil }
    func fullLogCommand(for check: CICheck) -> String? { nil }
    func unresolvedReviewThreads(of request: GitPullRequest, in folder: URL) async throws -> [ReviewThread] { [] }
    func resolveReviewThread(_ thread: ReviewThread, of request: GitPullRequest, in folder: URL) async throws {}
}
