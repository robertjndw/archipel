import Testing
@testable import GitKit

struct GitRemoteTests {
    @Test(arguments: [
        ("https://gitlab.com/group/sub/app.git", "https://gitlab.com/group/sub/app"),
        ("git@gitlab.com:group/sub/app.git", "https://gitlab.com/group/sub/app"),
        ("ssh://git@git.company.com:2222/team/app.git", "https://git.company.com/team/app"),
        ("https://user:token@Git.Company.com:8443/team/app", "https://git.company.com:8443/team/app"),
        ("http://gitea.local.lan/team/app.git", "http://gitea.local.lan/team/app"),
        ("git://codeberg.org/team/app.git\n", "https://codeberg.org/team/app"),
        ("git@bitbucket.org:team/app.git", "https://bitbucket.org/team/app"),
    ])
    func webURLIsTheRepositoryPage(remote: String, page: String) {
        #expect(GitRemote(remoteURL: remote)?.webURL?.absoluteString == page)
    }

    @Test func opensAPullRequestWhereGitHubWould() {
        func page(_ remote: String) -> String? { GitRemote(remoteURL: remote)?.newPullRequestURL(from: "feat/a#b")?.absoluteString }
        #expect(page("git@github.com:o/r.git") == "https://github.com/o/r/pull/new/feat/a%23b")
        #expect(page("ssh://git@ssh.github.com:443/o/r.git") == "https://github.com/o/r/pull/new/feat/a%23b")
        #expect(page("git@github.com-work:o/r.git") == "https://github.com/o/r/pull/new/feat/a%23b")
        #expect(page("work:o/r.git") == nil)
    }

    @Test(arguments: [
        "/local/path/repo.git",
        "file:///local/path/repo.git",
        "../sibling/repo",
        "./a:b/repo",
        "",
    ])
    func localPathsAreNoRemote(url: String) {
        #expect(GitRemote(remoteURL: url) == nil)
    }

    @Test(arguments: [
        // An alias from ~/.ssh/config, which only ssh can resolve.
        "git@work-github:team/app.git",
        // One segment names no repository on any forge.
        "https://git.company.com/app.git",
    ])
    func noPageWhenTheURLCantBeTrusted(url: String) {
        let remote = GitRemote(remoteURL: url)
        #expect(remote != nil)
        #expect(remote?.webURL == nil)
    }

    @Test(arguments: [
        ("github.com", Forge.gitHub),
        ("github.company.com", .gitHub),
        ("gitlab.com", .gitLab),
        ("GitLab.Company.com", .gitLab),
        ("bitbucket.org", .bitbucket),
        ("codeberg.org", .codeberg),
        ("git.company.com", .other),
        ("mygithub.com", .other),
    ])
    func forgeComesFromTheHost(host: String, forge: Forge) {
        #expect(Forge(host: host) == forge)
    }

    @Test func gitHubEnterpriseIsNoGitHubRemote() {
        let remote = GitRemote(remoteURL: "git@github.company.com:team/app.git")
        #expect(remote?.forge == .gitHub)
        #expect(remote.flatMap(GitHubRemote.init) == nil)
    }
}
