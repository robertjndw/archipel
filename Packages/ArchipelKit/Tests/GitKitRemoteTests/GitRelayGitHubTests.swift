import Foundation
import RemoteFolderKit
import Synchronization
import Testing
import TestSupport
@testable import GitKit

/// With a `gh` that only writes down what it was asked and prints what it is told to.
@Suite(.aFewAtATime) struct GitRelayGitHubTests {
    private func gitHub(_ world: RelayWorld, answering answer: String) async throws -> RelayedGitHub {
        try Data(answer.utf8).write(to: world.base.appending(path: "answer"))
        let gh = world.base.appending(path: "gh")
        try Data("#!/bin/sh\nhere=$(dirname \"$0\")\nprintf '%s\\n' \"$PWD\" \"$@\" >> \"$here/asked\"\ncat \"$here/answer\"\n".utf8).write(to: gh)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
        return RelayedGitHub(gitHub: GitHubClient(executable: gh, searchPATH: "/usr/bin:/bin"), relay: world.relay)
    }

    private func asked(_ world: RelayWorld) -> [String] {
        let text = (try? String(contentsOf: world.base.appending(path: "asked"), encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(at: world.base.appending(path: "asked"))
        return text.split(separator: "\n").map(String.init)
    }

    private func entry(_ number: Int, _ state: String = "OPEN", branch: String = "feat", owner: String = "O", head: String = "abc") -> String {
        #"{"number":\#(number),"url":"https://github.com/o/r/pull/\#(number)","title":"T","state":"\#(state)","isDraft":false,"headRefOid":"\#(head)","headRefName":"\#(branch)","headRepositoryOwner":{"login":"\#(owner)"}}"#
    }

    @Test func asksAboutTheBranchInTheApprovedRepository() async throws {
        let world = try await RelayWorld()
        try await world.there("git checkout -q -b 12")
        let gitHub = try await gitHub(world, answering: "[\(entry(3, branch: "12", owner: "stranger")),\(entry(4, "MERGED", branch: "12")),\(entry(2, branch: "12"))]")
        #expect(try await gitHub.changeRequest(in: world.repository)?.number == 2)
        let asked = asked(world)
        #expect(asked.first == NSHomeDirectory())
        #expect(asked.contains("--repo=github.com/o/r") && asked.contains("--head=12") && asked.contains("list") && !asked.contains("view"))

        try await world.there("git checkout -q --detach")
        #expect(try await gitHub.changeRequest(in: world.repository) == nil)
        #expect(self.asked(world).isEmpty)
        try await world.there("git checkout -q main; git config remote.origin.url https://github.com/o/private")
        await #expect(throws: GitRelayError.addressNotApproved(try world.approval("https://github.com/o/private"))) { try await gitHub.changeRequest(in: world.repository) }
        try await world.there("git config remote.origin.url https://gitlab.com/o/r")
        try world.approve("https://gitlab.com/o/r")
        await #expect(throws: GitRelayError.notOnGitHub) { try await gitHub.changeRequest(in: world.repository) }
        #expect(self.asked(world).isEmpty)
    }

    /// Its comments would be read with the login for the other host, and go to an agent on the machine.
    @Test func aPullRequestIsOnTheServerThatNamedIt() async throws {
        let world = try await RelayWorld()
        try await world.there("git config remote.origin.url https://github.example.net/o/r; git checkout -q -b feat")
        try world.approve("https://github.example.net/o/r")
        let gitHub = try await gitHub(world, answering: "[\(entry(2))]")
        #expect(try await gitHub.changeRequest(in: world.repository) == nil)
        try Data("[\(entry(2).replacing("https://github.com/o/r", with: "https://github.example.net/new/name"))]".utf8).write(to: world.base.appending(path: "answer"))
        #expect(try await gitHub.changeRequest(in: world.repository)?.number == 2)
    }

    /// A look for pull requests is made every minute for every worktree.
    @Test func branchesOfTheRemoteAreNotAskedFor() async throws {
        let world = try await RelayWorld()
        try await world.there("""
            for i in $(seq 300); do echo "create refs/remotes/origin/b$i HEAD"; done | git update-ref --stdin
            git update-ref refs/remotes/origin/trunk HEAD; git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/trunk; git checkout -q -b trunk
            """)
        let answered = Mutex(0)
        world.intercept { _, _, run in
            let output = try await run()
            answered.withLock { $0 += output.stdout.count }
            return output
        }
        let branch = try #require(try await world.relay.gitHubBranch(in: world.repository))
        #expect(branch.isDefault && branch.name.text == "trunk" && branch.repositories.map(\.argument) == ["github.com/o/r"])
        _ = try await world.relay.gitHubRepository(for: world.repository)
        #expect(answered.withLock { $0 } < 4000)
    }

    @Test func picksLikeGh() throws {
        func pick(_ entries: String, isDefault: Bool = false, commit: String? = nil) throws -> Int? {
            let branch = GitRelay.GitHubBranch(name: try #require(GitRelayName("feat")), owner: "o", commit: commit, isDefault: isDefault, repositories: [])
            return RelayedGitHub.request(for: branch, among: try GitHubParser.pullRequests(Data("[\(entries)]".utf8)))?.request.number
        }
        #expect(try pick("") == nil)
        #expect(try pick("\(entry(1)),\(entry(5, "MERGED"))") == 1)
        #expect(try pick("\(entry(1, "CLOSED")),\(entry(5, "MERGED"))") == 5)
        #expect(try pick("\(entry(1, "MERGED", head: "mine")),\(entry(5, "MERGED"))", commit: "mine") == 1)
        #expect(try pick(entry(5, "MERGED"), isDefault: true) == nil)
        #expect(try pick(entry(5), isDefault: true) == 5)
        #expect(try pick(entry(1, branch: "Feat")) == nil)
        #expect(try pick(#"{"number":1,"url":"https://github.com/o/r/pull/1","title":"T","state":"OPEN","isDraft":false,"headRefName":"feat","headRepositoryOwner":null}"#) == nil)
        #expect(throws: GitError.self) { try GitHubParser.pullRequests(Data("no".utf8)) }
    }

    @Test func aForkIsAskedAfterWhereItComesFrom() async throws {
        let world = try await RelayWorld()
        try await world.there("git remote add upstream https://github.com/up/r; git checkout -q -b feat")
        let gitHub = try await gitHub(world, answering: "[]")
        #expect(try await gitHub.changeRequest(in: world.repository) == nil)
        #expect(asked(world).filter { $0.hasPrefix("--repo") } == ["--repo=github.com/o/r"])
        try world.approve("https://github.com/up/r", of: "upstream")
        #expect(try await gitHub.changeRequest(in: world.repository) == nil)
        #expect(try await world.relay.gitHubRepository(for: world.repository) == "github.com/up/r")
        #expect(asked(world).filter { $0.hasPrefix("--repo") } == ["--repo=github.com/up/r", "--repo=github.com/o/r"])
    }

    /// The sheet that lists issues can only offer to approve the address when it knows that this is why.
    @Test func issuesSayWhichAddressWaitsForAnAnswer() async throws {
        let world = try await RelayWorld()
        GitClient.relay(through: world.relay)
        defer { GitClient.relay(through: nil) }
        let source = GitHubIssueSource(executable: URL(filePath: "/usr/bin/false"), searchPATH: "/usr/bin:/bin")
        world.relay.revoke(try world.approval(world.address))
        let expected = IssueSourceError.addressNotApproved(try world.approval(world.address))
        await #expect(throws: expected) { try await source.issues(in: world.repository) }
        await #expect(throws: expected) { try await source.issue("1", in: world.repository) }
        #expect(expected.localizedDescription.contains(world.address))
    }

    @Test func logsAndThreads() async throws {
        let world = try await RelayWorld()
        let gitHub = try await gitHub(world, answering: "build\tstep\t2026-01-01T00:00:00Z broken")
        // The link of a check is whatever the app that made it says.
        let check = CICheck(name: "x", status: .failed, detailsURL: URL(string: "https://evil.net/a/b/actions/runs/1/job/2"), logReference: "2")
        #expect(try await gitHub.failedLog(of: check, in: world.repository) == "broken")
        let first = asked(world)
        #expect(first == [NSHomeDirectory(), "run", "view", "--job", "2", "--log-failed", "--repo=github.com/o/r"])
        #expect(gitHub.fullLogCommand(for: check) == nil)

        let request = GitPullRequest(number: 7, url: try #require(URL(string: "https://github.com/o/r/pull/7")), title: "T", state: .open, isDraft: false)
        try Data(#"{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[]}}}}}"#.utf8).write(to: world.base.appending(path: "answer"))
        #expect(try await gitHub.unresolvedReviewThreads(of: request, in: world.repository).isEmpty)
        try Data(#"{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}"#.utf8).write(to: world.base.appending(path: "answer"))
        try await gitHub.resolveReviewThread(ReviewThread(id: "T_1", path: "a", line: 1, comments: []), of: request, in: world.repository)
        #expect(asked(world).filter { $0 == NSHomeDirectory() }.count == 2)
    }

    @Test func locations() throws {
        func location(_ address: String) throws -> String? { GitRelay.GitHubLocation(try GitRelayAddress(address))?.argument }
        #expect(try location("ssh://git@ssh.github.com:443/o/r.git") == "github.com/o/r")
        #expect(try location("https://github.example.net/o/r") == "github.example.net/o/r")
        for address in ["https://gitlab.com/o/r", "work:o/r", "https://github.com/o/r/x", "https://github.com/o"] { #expect(try location(address) == nil) }
    }
}
