import Foundation
import Testing
import TestSupport
@testable import GitKit

/// A repository with a remote whose `main` has moved on since `feature` branched off.
final class BranchConflictTests {
    let base: URL
    let repo: URL
    let git = GitClient()

    init() async throws {
        let temp = realpath(FileManager.default.temporaryDirectory.path, nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
        base = URL(filePath: temp).appending(path: "GitKitConflictTests-\(UUID().uuidString)")
        repo = base.appending(path: "repo")
        let origin = base.appending(path: "origin.git")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await run(["init", "-q", "--bare", "-b", "main", origin.path])
        try await sh("init", "-q", "-b", "main")
        try await sh("config", "user.name", "GitKit Tests")
        try await sh("config", "user.email", "tests@example.invalid")
        try await sh("config", "commit.gpgsign", "false")
        try await sh("remote", "add", "origin", origin.path)
        try write("shared.txt", "one\n")
        try write("folder/with space.txt", "one\n")
        try write("untouched.txt", "one\n")
        try await commit("base")
        try await sh("push", "-q", "origin", "main")
        try await sh("switch", "-q", "-c", "feature")
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    @Test func listsTheFilesThatConflictWithTheFetchedBase() async throws {
        try write("shared.txt", "feature\n")
        try write("folder/with space.txt", "feature\n")
        try await commit("feature")
        try await pushToMain { [self] in
            try write("shared.txt", "main\n")
            try write("folder/with space.txt", "main\n")
            try write("untouched.txt", "main\n")
        }
        // The local origin/main is still the old one: only the fetch makes the conflict visible.
        let before = try await shOutput("rev-parse", "HEAD")
        let conflicts = try await git.conflicts(withBase: "main", in: repo, fetchTimeout: .seconds(600))
        #expect(conflicts == BranchConflicts(remote: "origin", branch: "main", files: ["folder/with space.txt", "shared.txt"]))
        #expect(conflicts.ref == "origin/main")
        // Nothing was merged, staged or left half done.
        #expect(try await shOutput("rev-parse", "HEAD") == before)
        #expect(try await shOutput("status", "--porcelain") == "")
    }

    @Test func aCheckoutThatMergesCleanlyHasNoConflicts() async throws {
        try write("shared.txt", "feature\n")
        try await commit("feature")
        try await pushToMain { [self] in try write("untouched.txt", "main\n") }
        #expect(try await git.conflicts(withBase: "main", in: repo, fetchTimeout: .seconds(600)).files == [])
    }

    @Test func aFileDeletedOnOneSideAndEditedOnTheOtherConflicts() async throws {
        try write("shared.txt", "feature\n")
        try await commit("feature")
        try await pushToMain { [self] in try FileManager.default.removeItem(at: repo.appending(path: "shared.txt")) }
        #expect(try await git.conflicts(withBase: "main", in: repo, fetchTimeout: .seconds(600)).files == ["shared.txt"])
    }

    @Test func aBaseTheRemoteDoesNotHaveThrows() async throws {
        await #expect(throws: GitError.self) { try await self.git.conflicts(withBase: "gone", in: self.repo) }
    }

    @Test func aRefGitCannotMergeThrowsInsteadOfReadingAsClean() async throws {
        await #expect(throws: GitError.self) { try await self.git.conflictingFiles(merging: "refs/heads/nope", in: self.repo) }
    }

    @Test func readsMergeTreeOutput() {
        let tree = String(repeating: "a", count: 40)
        #expect(GitClient.conflictingFiles(status: 0, output: "\(tree)\0") == [])
        #expect(GitClient.conflictingFiles(status: 1, output: "\(tree)\0b.txt\0a b.txt\0b.txt\0") == ["b.txt", "a b.txt"])
        // An unknown ref also exits with 1, but prints no tree.
        #expect(GitClient.conflictingFiles(status: 1, output: "") == nil)
        #expect(GitClient.conflictingFiles(status: 128, output: "\(tree)\0") == nil)
    }

    @Test func picksTheRemoteOfTheBaseRepository() {
        #expect(GitClient.baseRemote(among: ["origin"]) == "origin")
        #expect(GitClient.baseRemote(among: ["origin", "upstream"]) == "upstream")
        #expect(GitClient.baseRemote(among: ["fork", "mine"]) == "fork")
        #expect(GitClient.baseRemote(among: []) == nil)
        // What gh wrote down wins over the naming convention.
        let resolved = "remote.origin.gh-resolved base\nremote.other.gh-resolved other/repo\n"
        #expect(GitClient.baseRemote(among: ["origin", "upstream"], ghResolved: resolved) == "origin")
        #expect(GitClient.baseRemote(among: ["upstream"], ghResolved: resolved) == "upstream")
    }

    /// Commits to `main` and pushes it, without the feature branch or its remote-tracking ref
    /// learning about it, the way a colleague's merge lands.
    private func pushToMain(_ change: () throws -> Void) async throws {
        try await sh("switch", "-q", "--detach", "main")
        try change()
        try await commit("main moves on")
        try await sh("push", "-q", "origin", "HEAD:refs/heads/main")
        try await sh("update-ref", "refs/remotes/origin/main", "main")
        try await sh("switch", "-q", "feature")
    }

    private func commit(_ message: String) async throws {
        try await sh("add", "-A")
        try await sh("commit", "-q", "-m", message)
    }

    private func write(_ path: String, _ contents: String) throws {
        let url = repo.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    private func sh(_ arguments: String...) async throws {
        try await run(["-C", repo.path] + arguments)
    }

    private func shOutput(_ arguments: String...) async throws -> String {
        try await run(["-C", repo.path] + arguments).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    private func run(_ arguments: [String]) async throws -> String {
        let result = try await runProcess(URL(filePath: "/usr/bin/git"), arguments)
        guard result.status == 0 else {
            throw GitError(message: "git \(arguments.joined(separator: " ")) failed")
        }
        return String(decoding: result.stdout, as: UTF8.self)
    }
}

struct ConflictPromptTests {
    private func request(base: String? = "main") -> GitPullRequest {
        GitPullRequest(
            number: 86, url: URL(string: "https://github.com/o/r/pull/86")!, title: "T", state: .open, isDraft: false,
            baseBranch: base, mergeability: .conflicting
        )
    }

    @Test func mergePromptNamesTheBaseAndTheFiles() {
        let conflicts = BranchConflicts(remote: "upstream", branch: "main", files: ["a.swift", "b/c.swift"])
        let text = ConflictPrompt.text(request: request(), conflicts: conflicts)
        #expect(text.hasPrefix("Pull request #86 has conflicts with main, so it can't be merged."))
        #expect(text.contains("`git fetch upstream main`, then `git merge upstream/main`"))
        #expect(text.contains("Conflicting files:\n- a.swift\n- b/c.swift"))
        #expect(!text.contains("rebase"))
    }

    @Test func rebasePromptWarnsAboutTheForcedPush() {
        let conflicts = BranchConflicts(remote: "origin", branch: "main", files: ["a.swift"])
        let text = ConflictPrompt.text(request: request(), conflicts: conflicts, strategy: .rebase)
        #expect(text.contains("`git rebase origin/main`"))
        #expect(text.contains("--force-with-lease"))
        #expect(text.contains("Conflicting file:\n- a.swift"))
    }

    @Test func withoutALocalAnswerTheBaseBranchIsStillNamed() {
        let text = ConflictPrompt.text(request: request(), conflicts: nil)
        #expect(text.contains("`git merge origin/main`"))
        #expect(!text.contains("Conflicting file"))
        let unnamed = ConflictPrompt.text(request: request(base: nil), conflicts: nil)
        #expect(unnamed.contains("conflicts with its base branch"))
        #expect(unnamed.contains("Merge the base branch into this branch"))
    }

    @Test func aCleanCheckoutIsToldToCompareWithThePushedBranch() {
        let text = ConflictPrompt.text(request: request(), conflicts: BranchConflicts(remote: "origin", branch: "main", files: []))
        #expect(text.contains("merges with origin/main without conflicts"))
        #expect(!text.contains("Conflicting file"))
    }

    @Test func instructionsCloseThePrompt() {
        let text = ConflictPrompt.text(request: request(), conflicts: nil, instructions: "  Push when done.\n")
        #expect(text.hasSuffix("\n\nPush when done."))
        #expect(ConflictPrompt.text(request: request(), conflicts: nil, instructions: "  \n") == ConflictPrompt.text(request: request(), conflicts: nil))
    }

    @Test func aLongListIsCut() {
        let files = (1...(ConflictPrompt.maxFiles + 5)).map { "f\($0).txt" }
        let text = ConflictPrompt.text(request: request(), conflicts: BranchConflicts(remote: "origin", branch: "main", files: files))
        #expect(text.contains("- f\(ConflictPrompt.maxFiles).txt\n- and 5 more"))
        #expect(!text.contains("f\(ConflictPrompt.maxFiles + 1).txt"))
    }
}

struct MergeabilityTests {
    private func request(_ mergeability: GitPullRequest.Mergeability, state: GitPullRequest.State = .open, head: String = "abc") -> GitPullRequest {
        GitPullRequest(
            number: 86, url: URL(string: "https://github.com/o/r/pull/86")!, title: "T", state: state, isDraft: false,
            headCommit: head, baseBranch: "main", mergeability: mergeability
        )
    }

    @Test func readsGitHubsMergeableState() throws {
        func parsed(_ field: String) throws -> GitPullRequest {
            let json = #"{"number":86,"url":"https://github.com/o/r/pull/86","title":"T","state":"OPEN","isDraft":false,\#(field)"statusCheckRollup":[]}"#
            return try GitHubParser.pullRequest(Data(json.utf8))
        }
        #expect(try parsed(#""mergeable":"CONFLICTING","#).mergeability == .conflicting)
        #expect(try parsed(#""mergeable":"MERGEABLE","#).mergeability == .mergeable)
        #expect(try parsed(#""mergeable":"UNKNOWN","#).mergeability == .unknown)
        #expect(try parsed(#""mergeable":7,"#).mergeability == .unknown)
        #expect(try parsed("").mergeability == .unknown)
        #expect(GitHubParser.pullRequestFields.contains("mergeable"))
    }

    @Test func onlyAnOpenPullRequestHasConflicts() {
        #expect(request(.conflicting).hasConflicts)
        #expect(!request(.mergeable).hasConflicts)
        #expect(!request(.unknown).hasConflicts)
        #expect(!request(.conflicting, state: .closed).hasConflicts)
    }

    @Test func anUnknownAnswerKeepsWhatWasKnownAboutTheSameCommits() {
        let known = PullRequestLookup(branch: "b", pullRequest: request(.conflicting), checkedAt: .now)
        let kept = PullRequestLookup.answered(request(.unknown), branch: "b", previous: known)
        #expect(kept.pullRequest?.mergeability == .conflicting)
        #expect(kept.isMergeabilityPending)
        #expect(kept.answer == .found(isSettling: true))

        // A push may have resolved the conflict, and another branch's answer says nothing.
        #expect(PullRequestLookup.answered(request(.unknown, head: "def"), branch: "b", previous: known).pullRequest?.mergeability == .unknown)
        #expect(PullRequestLookup.answered(request(.unknown), branch: "other", previous: known).pullRequest?.mergeability == .unknown)
        #expect(PullRequestLookup.answered(request(.unknown), branch: "b", previous: nil).isMergeabilityPending)
    }

    @Test func aKnownAnswerReplacesTheOldOneAndSettles() {
        let known = PullRequestLookup(branch: "b", pullRequest: request(.conflicting), checkedAt: .now, isMergeabilityPending: true)
        let fresh = PullRequestLookup.answered(request(.mergeable), branch: "b", previous: known)
        #expect(fresh.pullRequest?.mergeability == .mergeable)
        #expect(fresh.answer == .found(isSettling: false))
        // A merged pull request is never waited on, whatever the host says about it.
        #expect(PullRequestLookup.answered(request(.unknown, state: .merged), branch: "b", previous: known).answer == .found(isSettling: false))
    }
}
