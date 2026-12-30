import Foundation
import Testing
import TestSupport
@testable import GitKit

/// Lookups through a stand-in for `gh`, which answers by its arguments and writes them down.
final class GitHubLookupTests {
    let base: URL

    init() throws {
        base = FileManager.default.temporaryDirectory.appending(path: "GitHubLookupTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    private func client(_ script: String) throws -> GitHubClient {
        let gh = base.appending(path: "gh")
        try "#!/bin/sh\necho \"$*\" >> '\(base.path)/asked'\n\(script)\n".write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
        return GitHubClient(executable: gh, searchPATH: "/usr/bin:/bin")
    }

    private func asked() -> [String] {
        ((try? String(contentsOf: base.appending(path: "asked"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// `CI / build` once for each run, in the order given.
    private func pullRequest(runs: [(id: Int, conclusion: String)]) -> String {
        let rollup = runs.map { run in
            #"{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"\#(run.conclusion)","workflowName":"CI","detailsUrl":"https://github.com/o/r/actions/runs/\#(run.id)/job/1"}"#
        }
        return GitHubChecksParsingTests.pullRequest(rollup: "[\(rollup.joined(separator: ","))]")
    }

    @Test func aFailedPushRunIsNotHiddenByThePullRequestsRun() async throws {
        let gh = try client("""
        case "$1" in
        pr) echo '\(pullRequest(runs: [(9_101, "FAILURE"), (9_102, "SUCCESS")]))' ;;
        api) printf 'https://github.com/o/r/actions/runs/9101 push\\nhttps://github.com/o/r/actions/runs/9102 pull_request\\n' ;;
        esac
        """)
        let found = try #require(try await gh.changeRequest(in: base))
        #expect(found.checks.map(\.event) == ["push", "pull_request"])
        #expect(found.checkSummary == .failing(failed: 1, total: 2))
        #expect(asked().last?.contains("repos/o/r/actions/runs?head_sha=abc") == true)
        // What set a run off never changes, so the next lookup is one call again.
        #expect(try await gh.changeRequest(in: base) == found)
        #expect(asked().count == 3)
    }

    @Test func aSecondRunForTheSameReasonReplacesTheFirst() async throws {
        let gh = try client("""
        case "$1" in
        pr) echo '\(pullRequest(runs: [(9_201, "FAILURE"), (9_202, "SUCCESS")]))' ;;
        api) printf 'https://github.com/o/r/actions/runs/9201 push\\nhttps://github.com/o/r/actions/runs/9202 push\\n' ;;
        esac
        """)
        let found = try #require(try await gh.changeRequest(in: base))
        #expect(found.checks.map(\.event) == [nil])
        #expect(found.checkSummary == .passing(total: 1))
    }

    @Test func oneRunNeedsNoSecondQuestion() async throws {
        let gh = try client("echo '\(pullRequest(runs: [(9_301, "SUCCESS")]))'")
        #expect(try await gh.changeRequest(in: base)?.checks.count == 1)
        #expect(asked().count == 1)
    }

    @Test(arguments: [
        ("To get started with GitHub CLI, please run:  gh auth login", 4, CodeHostProblem.signedOut),
        ("HTTP 401: Bad credentials (https://api.github.com/graphql)\nTry authenticating with:  gh auth login", 1, .signedOut),
        ("X No default remote repository has been set.\nplease run `gh repo set-default` to select a default remote repository.", 1, .noDefaultRepository),
        ("none of the git remotes configured for this repository point to a known GitHub host. To tell gh about a new GitHub host, please use `gh auth login`", 1, .notOnHost),
        ("error connecting to api.github.com", 1, .failed("error connecting to api.github.com")),
    ])
    func aFailureSaysWhatItIsAbout(message: String, status: Int, problem: CodeHostProblem) async throws {
        try message.write(to: base.appending(path: "message"), atomically: true, encoding: .utf8)
        let gh = try client("cat '\(base.path)/message' >&2; exit \(status)")
        await #expect(throws: problem) { try await gh.changeRequest(in: base) }
    }

    @Test func aLookupThatNeverEndsIsGivenUp() async throws {
        let gh = try client("exec sleep 300")
        let start = ContinuousClock.now
        await #expect { try await gh.run(["pr", "view"], in: self.base, lookupTimeout: .seconds(1)) } throws: { $0.localizedDescription.contains("didn't answer") }
        #expect(ContinuousClock.now - start < .seconds(120))
    }

    @Test func readsEveryPageOfReviewThreads() async throws {
        func page(_ id: String, next: String?) -> String {
            #"{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":\#(next != nil),"endCursor":"\#(next ?? "")"},"nodes":[{"id":"\#(id)","isResolved":false,"isOutdated":false,"path":"a","line":1}]}}}}}"#
        }
        let gh = try client("""
        case "$*" in
        *after=C1*) echo '\(page("B", next: nil))' ;;
        *) echo '\(page("A", next: "C1"))' ;;
        esac
        """)
        let request = GitPullRequest(number: 1, url: try #require(URL(string: "https://github.com/o/r/pull/1")), title: "T", state: .open, isDraft: false)
        #expect(try await gh.unresolvedReviewThreads(of: request, in: base).map(\.id) == ["A", "B"])
    }

    @Test func readsTheReviewDecision() throws {
        func decision(_ value: String) throws -> GitPullRequest.ReviewDecision? {
            try GitHubParser.pullRequest(Data(#"{"number":1,"url":"https://github.com/o/r/pull/1","title":"T","state":"OPEN","isDraft":false,"reviewDecision":\#(value)}"#.utf8)).reviewDecision
        }
        #expect(try decision(#""CHANGES_REQUESTED""#) == .changesRequested)
        #expect(try decision(#""REVIEW_REQUIRED""#) == .reviewRequired)
        #expect(try decision(#""APPROVED""#) == .approved)
        #expect(try decision(#""""#) == nil)
        #expect(try decision("7") == nil)
        #expect(GitHubParser.pullRequestFields.contains("reviewDecision"))
    }

    @Test func manyWorktreesShareABudget() {
        let start = ContinuousClock.now
        var budget = PullRequestBudget()
        for lookup in 0..<PullRequestBudget.limit {
            #expect(!budget.isSpent(at: start + .seconds(lookup)))
            budget.record(at: start + .seconds(lookup))
        }
        let spent = start + .seconds(PullRequestBudget.limit)
        #expect(budget.isSpent(at: spent))
        #expect(!budget.isSpent(at: start + PullRequestBudget.window + .seconds(1)))
        // A poll then waits as long as for a finished pull request. What the user or a push asks for doesn't.
        let poll = PullRequestFreshness.foundLifetime
        #expect(!PullRequestFreshness.isDue(.none, age: .seconds(90), hasUpstream: true, requestedAge: poll, isSparing: true))
        #expect(PullRequestFreshness.isDue(.none, age: .seconds(90), hasUpstream: true, requestedAge: .seconds(30), isSparing: true))
        #expect(PullRequestFreshness.isDue(.none, age: poll, hasUpstream: true, requestedAge: poll, isSparing: true))
    }
}
