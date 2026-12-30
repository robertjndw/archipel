import Foundation
import Testing
@testable import GitKit

struct GitHubClientTests {
    @Test func decodesPullRequestJSON() throws {
        let json = #"{"number":42,"url":"https://github.com/o/r/pull/42","title":"Add thing","state":"MERGED","isDraft":false}"#
        let pr = try GitHubParser.pullRequest(Data(json.utf8))
        #expect(pr == GitPullRequest(number: 42, url: URL(string: "https://github.com/o/r/pull/42")!, title: "Add thing", state: .merged, isDraft: false))

        let draft = #"{"number":1,"url":"https://github.com/o/r/pull/1","title":"WIP","state":"OPEN","isDraft":true}"#
        let parsed = try GitHubParser.pullRequest(Data(draft.utf8))
        #expect(parsed.state == .open)
        #expect(parsed.isDraft)
        #expect(parsed.headCommit == nil)

        let withHead = #"{"number":7,"url":"https://github.com/o/r/pull/7","title":"Done","state":"MERGED","isDraft":false,"headRefOid":"0123abc"}"#
        #expect(try GitHubParser.pullRequest(Data(withHead.utf8)).headCommit == "0123abc")
    }

    @Test func rejectsUnknownStateAndGarbage() {
        let unknown = #"{"number":1,"url":"https://x.test/1","title":"t","state":"WEIRD","isDraft":false}"#
        #expect(throws: GitError.self) { try GitHubParser.pullRequest(Data(unknown.utf8)) }
        #expect(throws: GitError.self) { try GitHubParser.pullRequest(Data("not json".utf8)) }
    }

    @Test func missingExecutableYieldsNoClient() {
        #expect(GitHubClient(searchPATH: "/nonexistent/dir") == nil || FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/gh") || FileManager.default.isExecutableFile(atPath: "/usr/local/bin/gh"))
    }
}

struct GitHubRepositoryParsingTests {
    static let listing = #"""
    [{"description":"An agent orchestrator","isArchived":false,"isFork":false,"isPrivate":false,"name":"archipel","nameWithOwner":"me/archipel","owner":{"id":"MDQ6","login":"me"},"sshUrl":"git@github.com:me/archipel.git","updatedAt":"2026-11-26T20:12:11Z","url":"https://github.com/me/archipel"},
     {"description":"","isArchived":true,"isFork":true,"isPrivate":true,"name":"old","nameWithOwner":"me/old","owner":{"id":"MDQ7","login":"me"},"sshUrl":"git@github.com:me/old.git","updatedAt":"2024-01-02T03:04:05Z","url":"https://github.com/me/old"}]
    """#

    @Test func decodesRepositoryList() throws {
        let repositories = try GitHubParser.repositories(Data(Self.listing.utf8))
        #expect(repositories.count == 2)
        let first = repositories[0]
        #expect(first.id == "me/archipel")
        #expect(first.owner == "me")
        #expect(first.name == "archipel")
        #expect(first.description == "An agent orchestrator")
        #expect(!first.isPrivate && !first.isFork && !first.isArchived)
        #expect(first.updatedAt == ISO8601DateFormatter().date(from: "2026-11-26T20:12:11Z"))
        #expect(first.url == URL(string: "https://github.com/me/archipel"))
        #expect(first.sshURL == "git@github.com:me/archipel.git")

        let second = repositories[1]
        #expect(second.description == nil)
        #expect(second.isPrivate && second.isFork && second.isArchived)

        #expect(try GitHubParser.repositories(Data("[]".utf8)).isEmpty)
        #expect(throws: GitError.self) { try GitHubParser.repositories(Data("not json".utf8)) }
        #expect(throws: GitError.self) { try GitHubParser.repositories(Data(#"[{"name":"x"}]"#.utf8)) }
    }

    @Test func mergesNewestFirstWithoutDuplicates() {
        func repository(_ nameWithOwner: String, _ updated: TimeInterval?) -> GitHubRepository {
            let parts = nameWithOwner.split(separator: "/").map(String.init)
            return GitHubRepository(
                owner: parts[0], name: parts[1], nameWithOwner: nameWithOwner, updatedAt: updated.map(Date.init(timeIntervalSince1970:)),
                url: URL(string: "https://github.com/\(nameWithOwner)")!, sshURL: "git@github.com:\(nameWithOwner).git"
            )
        }
        let merged = GitHubParser.merged([
            repository("me/a", 10), repository("org/b", 30), repository("me/never", nil), repository("org/a", 20),
            repository("org/b", 30), repository("me/also-never", nil),
        ])
        #expect(merged.map(\.nameWithOwner) == ["org/b", "org/a", "me/a", "me/also-never", "me/never"])
    }
}

struct GitHubChecksParsingTests {
    @Test func readsWhenAChecksRunStartedAndEnded() {
        #expect(GitHubParser.checkDate("2026-01-01T00:00:00Z") == Date(timeIntervalSince1970: 1_767_225_600))
        // What gh writes for a run that has not started or ended.
        #expect(GitHubParser.checkDate("0001-01-01T00:00:00Z") == nil)
        #expect(GitHubParser.checkDate("") == nil)
    }

    static func pullRequest(rollup: String, state: String = "OPEN") -> String {
        #"{"number":86,"url":"https://github.com/o/r/pull/86","title":"T","state":"\#(state)","isDraft":false,"headRefOid":"abc","statusCheckRollup":\#(rollup)}"#
    }

    @Test func decodesAMixOfCheckRunsAndStatusContexts() throws {
        let rollup = #"""
        [{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"FAILURE","workflowName":"CI","detailsUrl":"https://github.com/o/r/actions/runs/123/job/456"},
         {"__typename":"CheckRun","name":"lint","status":"IN_PROGRESS","conclusion":"","workflowName":"CI","detailsUrl":"https://github.com/o/r/actions/runs/123/job/457"},
         {"__typename":"CheckRun","name":"docs","status":"COMPLETED","conclusion":"SKIPPED","workflowName":"Docs","detailsUrl":"https://github.com/o/r/actions/runs/124/job/1"},
         {"__typename":"CheckRun","name":"neutral","status":"COMPLETED","conclusion":"NEUTRAL","workflowName":"","detailsUrl":"https://example.com/check"},
         {"__typename":"CheckRun","name":"later","status":"COMPLETED","conclusion":"SOMETHING_NEW"},
         {"__typename":"CheckRun","name":"queued","status":"COMPLETED","conclusion":null},
         {"__typename":"StatusContext","context":"ci/circleci","state":"ERROR","targetUrl":"https://circleci.com/x"},
         {"__typename":"StatusContext","context":"deploy","state":"EXPECTED"},
         {"__typename":"StatusContext","context":"ok","state":"SUCCESS"},
         {"__typename":"FutureThing","name":"x"},
         {"__typename":"CheckRun","status":"COMPLETED"},
         42, "garbage", null,
         {"__typename":"CheckRun","name":"timeout","status":"COMPLETED","conclusion":"TIMED_OUT","workflowName":"CI"}]
        """#
        let pr = try GitHubParser.pullRequest(Data(Self.pullRequest(rollup: rollup).utf8))
        #expect(pr.host == .gitHub)
        #expect(pr.displayNumber == "#86")
        #expect(pr.checks.map(\.name) == ["build", "lint", "docs", "neutral", "later", "queued", "ci/circleci", "deploy", "ok", "timeout"])
        #expect(pr.checks.map(\.status) == [.failed, .pending, .skipped, .passed, .passed, .pending, .failed, .pending, .passed, .failed])
        #expect(pr.checks[0] == CICheck(
            name: "build", workflow: "CI", status: .failed,
            detailsURL: URL(string: "https://github.com/o/r/actions/runs/123/job/456"), logReference: "456"
        ))
        #expect(pr.checks[3].workflow == nil)
        #expect(pr.checks[3].logReference == nil)
        #expect(pr.checks[6].logReference == nil)
        #expect(pr.checks[6].detailsURL == URL(string: "https://circleci.com/x"))
        #expect(pr.checkSummary == .failing(failed: 3, total: 10))
    }

    @Test func aBrokenRollupStillYieldsThePullRequest() throws {
        let pr = try GitHubParser.pullRequest(Data(Self.pullRequest(rollup: #"{"not":"a list"}"#).utf8))
        #expect(pr.number == 86)
        #expect(pr.checks.isEmpty)
        #expect(pr.checkSummary == nil)
    }

    @Test func mergedPullRequestWithoutChecks() throws {
        let pr = try GitHubParser.pullRequest(Data(Self.pullRequest(rollup: "[]", state: "MERGED").utf8))
        #expect(pr.state == .merged)
        #expect(pr.checks.isEmpty)
        #expect(pr.checkSummary == nil)
        // Older answers without the field at all decode the same.
        let without = #"{"number":1,"url":"https://github.com/o/r/pull/1","title":"t","state":"MERGED","isDraft":false}"#
        #expect(try GitHubParser.pullRequest(Data(without.utf8)).checks.isEmpty)
    }

    @Test func keepsTheLastOfTwoChecksWithTheSameWorkflowAndName() throws {
        let rollup = #"""
        [{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"FAILURE","workflowName":"CI"},
         {"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","workflowName":"Release"},
         {"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","workflowName":"CI"},
         {"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","workflowName":"CI"}]
        """#
        let pr = try GitHubParser.pullRequest(Data(Self.pullRequest(rollup: rollup).utf8))
        #expect(pr.checks.map { "\($0.workflow ?? "")/\($0.name)" } == ["Release/build", "CI/test", "CI/build"])
        #expect(pr.checkSummary == .passing(total: 3))
    }

    @Test func readsTheJobIDFromAnActionsJobPage() {
        #expect(GitHubParser.jobID(from: URL(string: "https://github.com/o/r/actions/runs/123/job/456")!) == "456")
        #expect(GitHubParser.jobID(from: URL(string: "https://ghe.example.com/o/r/actions/runs/1/job/2?pr=3")!) == "2")
        #expect(GitHubParser.jobID(from: URL(string: "https://github.com/o/r/actions/runs/123")!) == nil)
        #expect(GitHubParser.jobID(from: URL(string: "https://github.com/o/r/actions/runs/123/job/abc")!) == nil)
        #expect(GitHubParser.jobID(from: URL(string: "https://circleci.com/gh/o/r/123")!) == nil)
    }

    @Test func cleansTheFailedLogLines() {
        let log = "build\tRun tests\t2026-12-01T10:00:00.1234567Z \u{1B}[31merror\u{1B}[0m: boom\n"
            + "build\tRun tests\t\u{FEFF}2026-12-01T10:00:01Z first\n"
            + "build\tRun tests\tno timestamp here\n"
            + "a line in another shape\r\n"
            + "build\tRun tests\t2026-12-01T10:00:02.5Z \tindented"
        #expect(GitHubParser.cleanedLog(log) == "\u{1B}[31merror\u{1B}[0m: boom\nfirst\nno timestamp here\na line in another shape\n\tindented")
    }

    @Test func dropsActionsFoldMarkers() {
        let log = "t\tS\t2026-12-01T10:00:00Z ##[group]Run swift test\nt\tS\t2026-12-01T10:00:01Z output\nt\tS\t2026-12-01T10:00:02Z ##[endgroup]\n"
            + "t\tS\t2026-12-01T10:00:03Z ##[error]Process completed with exit code 1."
        #expect(GitHubParser.cleanedLog(log) == "Run swift test\noutput\n##[error]Process completed with exit code 1.")
    }

    @Test func fullLogCommandNeedsAJob() throws {
        let client = GitHubClient(executable: URL(filePath: "/usr/bin/false"), searchPATH: "")
        #expect(client.fullLogCommand(for: CICheck(name: "x", status: .failed, logReference: "456")) == "gh run view --job 456 --log-failed")
        #expect(client.fullLogCommand(for: CICheck(name: "x", status: .failed)) == nil)
    }

    @Test func readsThePullRequestAddress() {
        #expect(GitHubParser.pullRequestAddress(URL(string: "https://github.com/o/r/pull/86")!) == .init(host: "github.com", owner: "o", name: "r"))
        #expect(GitHubParser.pullRequestAddress(URL(string: "https://ghe.example.com/team/app/pull/3/files")!) == .init(host: "ghe.example.com", owner: "team", name: "app"))
        #expect(GitHubParser.pullRequestAddress(URL(string: "https://github.com/o/r/issues/86")!) == nil)
        #expect(GitHubParser.pullRequestAddress(URL(string: "https://github.com/o/r")!) == nil)
    }

    @Test func keepsOnlyUnresolvedThreadsAndMarksTheOutdated() throws {
        let json = #"""
        {"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[
          {"id":"PRRT_1","isResolved":false,"isOutdated":false,"path":"a.swift","line":12,"originalLine":10,"comments":{"nodes":[
            {"author":{"login":"rev"},"body":"Rename this","url":"https://github.com/o/r/pull/86#discussion_r1","createdAt":"2026-12-01T10:00:00Z"},
            {"author":null,"body":"Why?"}]}},
          {"id":"PRRT_2","isResolved":true,"isOutdated":false,"path":"b.swift","line":1,"comments":{"nodes":[]}},
          {"id":"PRRT_3","isResolved":false,"isOutdated":true,"path":"c.swift","line":null,"comments":{"nodes":[]}},
          {"isResolved":false,"isOutdated":false,"path":"d.swift","line":null,"originalLine":4,"comments":{"nodes":[{"author":{"login":"x"},"body":"Hm","url":"","createdAt":"yesterday"}]}},
          {"id":"PRRT_5","isResolved":false,"isOutdated":false,"path":"e.swift","line":null,"originalLine":null}
        ]}}}}}
        """#
        let (all, next) = try GitHubParser.unresolvedReviewThreads(Data(json.utf8))
        #expect(next == nil)
        #expect(all.map(\.isOutdated) == [false, true, false, false])
        let threads = all.filter { !$0.isOutdated }
        #expect(threads[0] == ReviewThread(id: "PRRT_1", path: "a.swift", line: 12, comments: [
            .init(
                author: "rev", body: "Rename this", url: URL(string: "https://github.com/o/r/pull/86#discussion_r1"),
                createdAt: ISO8601DateFormatter().date(from: "2026-12-01T10:00:00Z")
            ),
            .init(author: "ghost", body: "Why?"),
        ]))
        #expect(threads[1] == ReviewThread(id: "", path: "d.swift", line: 4, comments: [.init(author: "x", body: "Hm")]))
        #expect(threads[2] == ReviewThread(id: "PRRT_5", path: "e.swift", line: nil, comments: []))

        #expect(throws: GitError.self) { try GitHubParser.unresolvedReviewThreads(Data(#"{"data":{"repository":null},"errors":[{"message":"x"}]}"#.utf8)) }
        #expect(throws: GitError.self) { try GitHubParser.unresolvedReviewThreads(Data("nope".utf8)) }
    }

    @Test func readsTheBranchesWhenGiven() throws {
        let json = #"{"number":86,"url":"https://github.com/o/r/pull/86","title":"T","state":"OPEN","isDraft":false,"headRefName":"feat/ci-view","baseRefName":"main"}"#
        let pr = try GitHubParser.pullRequest(Data(json.utf8))
        #expect(pr.headBranch == "feat/ci-view")
        #expect(pr.baseBranch == "main")
        #expect(GitHubParser.pullRequestFields.contains("headRefName"))
        #expect(GitHubParser.pullRequestFields.contains("baseRefName"))

        // Missing, empty or of another type: the pull request still decodes, without branches.
        let odd = #"{"number":86,"url":"https://github.com/o/r/pull/86","title":"T","state":"OPEN","isDraft":false,"headRefName":"","baseRefName":7}"#
        let parsed = try GitHubParser.pullRequest(Data(odd.utf8))
        #expect(parsed.headBranch == nil)
        #expect(parsed.baseBranch == nil)
        #expect(try GitHubParser.pullRequest(Data(Self.pullRequest(rollup: "[]").utf8)).headBranch == nil)
    }

    @Test func resolvesAThreadOnThePullRequestsHost() throws {
        let request = GitPullRequest(number: 3, url: URL(string: "https://ghe.example.com/team/app/pull/3")!, title: "T", state: .open, isDraft: false)
        let arguments = try GitHubParser.resolveThreadArguments(ReviewThread(id: "PRRT_9", path: "a.swift", line: 1, comments: []), of: request)
        #expect(arguments == [
            "api", "graphql", "--hostname", "ghe.example.com",
            "-f", "query=mutation($id:ID!){resolveReviewThread(input:{threadId:$id}){thread{id isResolved}}}",
            "-f", "id=PRRT_9",
        ])

        #expect(throws: GitError.self) {
            try GitHubParser.resolveThreadArguments(ReviewThread(path: "a.swift", line: 1, comments: []), of: request)
        }
        var elsewhere = request
        elsewhere.url = URL(string: "https://ghe.example.com/team/app")!
        #expect(throws: GitError.self) {
            try GitHubParser.resolveThreadArguments(ReviewThread(id: "PRRT_9", path: "a.swift", line: 1, comments: []), of: elsewhere)
        }
    }

    @Test func onlyAnExplicitlyResolvedThreadCounts() throws {
        try GitHubParser.confirmResolved(Data(#"{"data":{"resolveReviewThread":{"thread":{"id":"PRRT_9","isResolved":true}}}}"#.utf8))
        #expect(throws: GitError.self) {
            try GitHubParser.confirmResolved(Data(#"{"data":{"resolveReviewThread":{"thread":{"id":"PRRT_9","isResolved":false}}}}"#.utf8))
        }
        #expect(throws: GitError.self) {
            try GitHubParser.confirmResolved(Data(#"{"data":{"resolveReviewThread":null},"errors":[{"message":"no"}]}"#.utf8))
        }
        #expect(throws: GitError.self) { try GitHubParser.confirmResolved(Data("nope".utf8)) }
    }

    @Test func namesTheHost() {
        #expect(CodeHostKind.gitHub.displayName == "GitHub")
    }
}
