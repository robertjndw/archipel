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
