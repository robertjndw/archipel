import Foundation
import Testing
import TestSupport
@testable import GitKit

// Swift Testing has an `Issue` of its own.
private typealias Issue = GitKit.Issue

struct GitHubIssueParsingTests {
    @Test func decodesListNewestFirst() throws {
        let json = #"""
        [{"number":15351,"title":"Older","updatedAt":"2026-12-15T14:14:57Z","url":"https://github.com/cli/cli/issues/15351"},
         {"number":15354,"title":"Newer","updatedAt":"2026-12-15T14:15:22Z","url":"https://github.com/cli/cli/issues/15354"},
         {"number":9,"title":"A pull request","updatedAt":"2026-12-16T00:00:00Z","url":"https://github.com/cli/cli/pull/9"}]
        """#
        let issues = try GitHubIssueParser.issues(Data(json.utf8))
        #expect(issues.map(\.id) == ["15354", "15351"])
        let first = issues[0]
        #expect(first.label == "#15354")
        #expect(first.title == "Newer")
        #expect(first.url == URL(string: "https://github.com/cli/cli/issues/15354"))
        #expect(first.updatedAt == ISO8601DateFormatter().date(from: "2026-12-15T14:15:22Z"))
        #expect(first.body == nil)

        #expect(try GitHubIssueParser.issues(Data("[]".utf8)).isEmpty)
        #expect(throws: IssueSourceError.self) { try GitHubIssueParser.issues(Data("not json".utf8)) }
    }

    @Test func decodesOneIssueWithBody() throws {
        let json = #"{"body":"Steps:\r\n1. Open","number":42,"title":"Crash","updatedAt":"2026-03-02T23:20:00Z","url":"https://github.com/o/r/issues/42"}"#
        let issue = try GitHubIssueParser.issue(Data(json.utf8))
        #expect(issue == Issue(
            id: "42", label: "#42", title: "Crash", url: URL(string: "https://github.com/o/r/issues/42")!,
            updatedAt: ISO8601DateFormatter().date(from: "2026-03-02T23:20:00Z"), body: "Steps:\r\n1. Open"
        ))
    }

    /// `gh issue view 1 -R cli/cli` answers with the pull request of that number.
    @Test func rejectsAPullRequest() {
        let json = #"{"body":"this PR implements","number":1,"title":"interactive pr list","updatedAt":"2026-03-02T23:20:00Z","url":"https://github.com/cli/cli/pull/1"}"#
        #expect(throws: IssueSourceError.failed("#1 is a pull request, not an issue.")) { try GitHubIssueParser.issue(Data(json.utf8)) }
    }

    @Test func readMoreCommandOnlyForNumbers() {
        let source = GitHubIssueSource(searchPATH: { "" })
        #expect(source.readMoreCommand(for: "42") == "gh issue view 42")
        #expect(source.readMoreCommand(for: "ENG-123") == nil)
        #expect(source.readMoreCommand(for: "-1") == nil)
        #expect(source.platformName == "GitHub")
    }
}

struct GitHubIssueReferenceTests {
    private func id(_ typed: String, origin: String? = "git@github.com:Owner/Repo.git") -> String? {
        GitHubIssueSource(searchPATH: { "" }).issueID(fromTyped: typed, origin: origin)
    }

    @Test func hashNumber() {
        #expect(id("#42") == "42")
        #expect(id("  #42 ") == "42")
        #expect(id("#42", origin: nil) == "42")
        #expect(id("#007") == "7")
        #expect(id("#0") == nil)
        #expect(id("#") == nil)
        #expect(id("#42abc") == nil)
        #expect(id("#-1") == nil)
        #expect(id("#٤٢") == nil)
    }

    @Test func bareNumberIsNotAnIssue() {
        #expect(id("42") == nil)
        #expect(id("ENG-123") == nil)
    }

    @Test func linksToTheOriginsRepository() {
        #expect(id("https://github.com/Owner/Repo/issues/42") == "42")
        #expect(id("https://github.com/owner/repo/issues/42/") == "42")
        #expect(id("https://GitHub.com/OWNER/repo/issues/42?foo=bar#issuecomment-1") == "42")
        #expect(id("https://www.github.com/owner/repo/issues/42") == "42")
        #expect(id("https://github.com/owner/repo/issues/42", origin: "https://github.com/owner/repo") == "42")
        #expect(id("https://github.com/owner/repo/issues/42", origin: "ssh://git@ssh.github.com:443/owner/repo.git") == "42")
    }

    @Test func rejectsOtherLinks() {
        #expect(id("https://github.com/owner/repo/pull/42") == nil)
        #expect(id("https://github.com/other/repo/issues/42") == nil)
        #expect(id("https://github.com/owner/repo-fork/issues/42") == nil)
        #expect(id("https://gitlab.com/owner/repo/issues/42") == nil)
        #expect(id("https://github.com/owner/repo/issues/42/comments") == nil)
        #expect(id("https://github.com/owner/repo/issues") == nil)
        #expect(id("ftp://github.com/owner/repo/issues/42") == nil)
        #expect(id("https://github.com/owner/repo/issues/42", origin: nil) == nil)
        #expect(id("https://github.com/owner/repo/issues/42", origin: "/local/path/repo") == nil)
    }

    @Test func enterpriseHosts() {
        let origin = "git@github.example.com:team/app.git"
        #expect(id("https://github.example.com/team/app/issues/5", origin: origin) == "5")
        #expect(id("https://github.example.com/team/app/issues/5", origin: "https://github.example.com:8443/team/app") == "5")
        #expect(id("https://github.com/team/app/issues/5", origin: origin) == nil)
        #expect(GitHubRemote(remoteURL: origin) == nil)
    }

    @Test func parsesRemoteForms() {
        typealias Remote = GitHubIssueParser.RemoteRepository
        let expected = Remote(remoteURL: "https://h.test/o/r")
        #expect(expected?.host == "h.test")
        #expect(expected?.owner == "o")
        #expect(expected?.repository == "r")
        for form in ["https://h.test/o/r.git", "https://user@h.test/o/r/", "ssh://git@h.test:22/o/r", "git@h.test:o/r.git", "h.test:o/r"] {
            #expect(Remote(remoteURL: form) == expected, "\(form)")
        }
        #expect(Remote(remoteURL: "/srv/git/r.git") == nil)
        #expect(Remote(remoteURL: "https://h.test/only-owner") == nil)
    }
}

struct GitHubIssueErrorTests {
    private func translate(_ stderr: String, status: Int32 = 1, label: String? = nil) -> IssueSourceError {
        GitHubIssueParser.error(from: GitProcess.Output(status: status, stdout: "", stderr: stderr), issueLabel: label)
    }

    private func isUnsupported(_ error: IssueSourceError) -> Bool {
        if case .unsupportedRepository = error { true } else { false }
    }

    private func isSignedOut(_ error: IssueSourceError) -> Bool {
        if case .signedOut = error { true } else { false }
    }

    // Messages below are what gh 2.107 printed.

    @Test func signedOut() {
        let noAccount = "To get started with GitHub CLI, please run:  gh auth login\nAlternatively, populate the GH_TOKEN environment variable with a GitHub API authentication token.\n"
        #expect(isSignedOut(translate(noAccount, status: 4)))
        #expect(isSignedOut(translate("", status: 4)))
        #expect(isSignedOut(translate("HTTP 401: Bad credentials (https://api.github.com/graphql)\nTry authenticating with:  gh auth login -h github.com\n")))
        #expect(translate(noAccount, status: 4).errorDescription?.contains("gh auth login") == true)
    }

    @Test func noRemotes() {
        #expect(isUnsupported(translate("no git remotes found\n")))
    }

    @Test func noKnownGitHubHost() {
        let error = translate("none of the git remotes configured for this repository point to a known GitHub host. To tell gh about a new GitHub host, please use `gh auth login`\n")
        #expect(isUnsupported(error))
    }

    @Test func notARepository() {
        #expect(isUnsupported(translate("failed to run git: fatal: not a git repository (or any of the parent directories): .git\n")))
    }

    @Test func issuesDisabled() {
        #expect(isUnsupported(translate("the 'torvalds/linux' repository has disabled issues\n")))
    }

    @Test func notFound() {
        let stderr = "GraphQL: Could not resolve to an issue or pull request with the number of 99999999. (repository.issue)\n"
        #expect(translate(stderr, label: "#99999999") == .failed("Issue #99999999 doesn't exist in this repository."))
        #expect(translate(stderr) == .failed("The issue doesn't exist in this repository."))
    }

    @Test func anythingElseKeepsGhsMessage() {
        let stderr = "GraphQL: Could not resolve to a Repository with the name 'cli/doesnotexist-xyz'. (repository)\n"
        #expect(translate(stderr) == .failed("GraphQL: Could not resolve to a Repository with the name 'cli/doesnotexist-xyz'. (repository)"))
        #expect(translate("", status: 2) == .failed("gh failed with exit code 2."))
    }
}

/// Runs the adapter against a script standing in for gh, which records how it was called.
struct GitHubIssueSourceProcessTests {
    private let base: URL

    init() throws {
        let temp = realpath(FileManager.default.temporaryDirectory.path, nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
        base = URL(filePath: temp).appending(path: "GitHubIssueSourceTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base.appending(path: "repo"), withIntermediateDirectories: true)
    }

    private func stub(_ script: String) throws -> URL {
        let url = base.appending(path: "gh")
        try ("#!/bin/sh\n" + script).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @Test func listsAndViewsThroughGh() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let log = base.appending(path: "log")
        let gh = try stub("""
        pwd > "\(log.path)"
        printf '%s\\n' "$@" >> "\(log.path)"
        case "$2" in
        list) echo '[{"number":3,"title":"Three","updatedAt":"2026-01-01T00:00:00Z","url":"https://github.com/o/r/issues/3"}]' ;;
        view) echo '{"body":"Text","number":3,"title":"Three","updatedAt":"2026-01-01T00:00:00Z","url":"https://github.com/o/r/issues/3"}' ;;
        esac
        """)
        let folder = base.appending(path: "repo")
        let source = GitHubIssueSource(executable: gh, searchPATH: "/usr/bin:/bin")

        let issues = try await source.issues(in: folder)
        #expect(issues.map(\.id) == ["3"])
        var lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines.first == folder.path)
        #expect(Array(lines.dropFirst()) == [
            "issue", "list", "--state", "open", "--limit", "100", "--search", "sort:updated-desc", "--json", "number,title,url,updatedAt",
        ])

        let issue = try await source.issue("3", in: folder)
        #expect(issue.body == "Text")
        lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines.first == folder.path)
        #expect(Array(lines.dropFirst()) == ["issue", "view", "3", "--json", "number,title,url,updatedAt,body"])
    }

    @Test func translatesFailures() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let gh = try stub("echo 'no git remotes found' >&2\nexit 1\n")
        let source = GitHubIssueSource(executable: gh, searchPATH: "/usr/bin:/bin")
        await #expect(throws: IssueSourceError.unsupportedRepository(help: "This repository has no remote, so it has no GitHub issues.")) {
            try await source.issues(in: base.appending(path: "repo"))
        }
        // Not a number, so gh is never asked.
        await #expect(throws: IssueSourceError.self) { try await source.issue("--web", in: base.appending(path: "repo")) }
    }

    @Test func missingGhIsToolMissing() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let source = GitHubIssueSource(searchPATH: { base.path }, fallbackDirectories: [])
        await #expect {
            try await source.issues(in: base)
        } throws: { error in
            if case .toolMissing = error as? IssueSourceError { true } else { false }
        }
    }
}
