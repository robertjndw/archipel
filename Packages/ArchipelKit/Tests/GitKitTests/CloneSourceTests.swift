import Foundation
import Testing
@testable import GitKit

struct CloneSourceTests {
    @Test func acceptsGitURLs() throws {
        let https = try #require(CloneSource(typed: "  https://gitlab.com/group/sub/tool.git \n"))
        #expect(https.url == "https://gitlab.com/group/sub/tool.git")
        #expect(https.folderName == "tool")
        #expect(https.gitHub == nil)

        #expect(CloneSource(typed: "http://example.com/repo")?.folderName == "repo")
        #expect(CloneSource(typed: "git://example.com/projects/thing.git/")?.folderName == "thing")

        let ssh = try #require(CloneSource(typed: "ssh://git@example.com:2222/team/app.git"))
        #expect(ssh.url == "ssh://git@example.com:2222/team/app.git")
        #expect(ssh.folderName == "app")

        let scp = try #require(CloneSource(typed: "git@example.com:team/app.git"))
        #expect(scp.url == "git@example.com:team/app.git")
        #expect(scp.folderName == "app")
    }

    @Test func expandsShorthandPerProtocol() throws {
        let https = try #require(CloneSource(typed: "robertjndw/archipel"))
        #expect(https.url == "https://github.com/robertjndw/archipel.git")
        #expect(https.folderName == "archipel")
        #expect(https.gitHub?.owner == "robertjndw")
        #expect(https.gitHub?.repository == "archipel")

        let ssh = try #require(CloneSource(typed: "robertjndw/archipel", gitHubProtocol: .ssh))
        #expect(ssh.url == "git@github.com:robertjndw/archipel.git")
        #expect(ssh.gitHub == https.gitHub)

        #expect(CloneSource(typed: "o-1/my.repo_x")?.folderName == "my.repo_x")
        #expect(CloneSource(typed: "owner/repo.git")?.url == "https://github.com/owner/repo.git")
    }

    @Test func normalizesGitHubPageURLs() {
        for page in [
            "https://github.com/o/r",
            "https://github.com/o/r.git",
            "https://github.com/o/r/",
            "https://github.com/o/r/tree/main/Sources/x",
            "https://github.com/o/r/pull/3",
            "https://github.com/o/r/blob/main/README.md#usage",
            "https://github.com/o/r?tab=readme-ov-file",
            "http://www.github.com/o/r",
            "github.com/o/r/issues",
        ] {
            let source = CloneSource(typed: page)
            #expect(source?.url == "https://github.com/o/r.git", "\(page)")
            #expect(source?.folderName == "r", "\(page)")
            #expect(source?.gitHub?.owner == "o", "\(page)")
        }
        // A remote URL is cloned as typed, whatever gh prefers.
        #expect(CloneSource(typed: "git@github.com:o/r.git", gitHubProtocol: .https)?.url == "git@github.com:o/r.git")
        #expect(CloneSource(typed: "ssh://git@github.com/o/r", gitHubProtocol: .https)?.gitHub?.repository == "r")
    }

    @Test func acceptsExistingLocalFolders() throws {
        let temp = realpath(FileManager.default.temporaryDirectory.path, nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
        let folder = URL(filePath: temp).appending(path: "CloneSourceTests-\(UUID().uuidString)/my repo.git")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }

        let local = try #require(CloneSource(typed: folder.path))
        #expect(local.url == folder.path)
        #expect(local.folderName == "my repo")
        #expect(local.gitHub == nil)

        let file = try #require(CloneSource(typed: folder.absoluteString))
        #expect(file.url == folder.absoluteString)
        #expect(file.folderName == "my repo")

        #expect(CloneSource(typed: "~/")?.url == FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false).trimmingSuffix("/"))
        #expect(CloneSource(typed: folder.path + "-missing") == nil)
        #expect(CloneSource(typed: "file:///definitely/not/here") == nil)
    }

    @Test func rejectsEverythingElse() {
        for text in [
            "", "   ", "archipel", "a/b/c", "owner/", "/owner", "own er/repo", "owner/re po", "owner/..",
            "https://github.com/onlyowner", "https://", "https://example.com", "https://example.com/",
            "ftp://example.com/r.git", "https://exa mple.com/r.git", "user@host", "user@host:", "@host:path",
            "C:\\code\\repo", "owner_x/repo", "relative/../path/x",
        ] {
            #expect(CloneSource(typed: text) == nil, "\(text)")
        }
    }

    @Test func buildsFromListedRepository() {
        let repository = GitHubRepository(
            owner: "o", name: "r", nameWithOwner: "o/r", url: URL(string: "https://github.com/o/r")!, sshURL: "git@github.com:o/r.git"
        )
        let https = CloneSource(repository: repository, gitHubProtocol: .https)
        #expect(https.url == "https://github.com/o/r.git")
        #expect(https.folderName == "r")
        #expect(https.gitHub?.owner == "o")
        #expect(CloneSource(repository: repository, gitHubProtocol: .ssh).url == "git@github.com:o/r.git")
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
