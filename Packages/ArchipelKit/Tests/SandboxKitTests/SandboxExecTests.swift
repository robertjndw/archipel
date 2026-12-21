import Darwin
import Foundation
import Testing
import TestSupport
import SandboxKit

/// Whether this process may start sandbox-exec at all. A process that is sandboxed already (some
/// agent harnesses and CI wrappers are) cannot apply a second profile, so every run would fail
/// for a reason that has nothing to do with the profile.
///
/// The probe needs a rule beyond `(allow default)`: inside a sandbox, a bare `(allow default)`
/// profile still applies fine, and only a real one fails.
private let sandboxExecWorks = Task<Bool, Never> {
    let output = try? await runProcess(
        URL(filePath: SandboxWrap.executable),
        ["-p", "(version 1)(allow default)(deny file-write*)", "/usr/bin/true"]
    )
    return output?.status == 0
}

@Suite(.enabled("sandbox-exec cannot apply a profile here, most likely because the tests already run in a sandbox") {
    await sandboxExecWorks.value
})
final class SandboxExecTests {
    let root: URL
    let profiles: URL

    var listeners: [Int32] = []
    var extraFolders: [URL] = []

    init() throws {
        let temp = SandboxPath.resolvedPath(FileManager.default.temporaryDirectory)
        root = URL(filePath: temp).appending(path: "SandboxExecTests-\(UUID().uuidString)")
        profiles = root.appending(path: "profiles")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        for fd in listeners { close(fd) }
        for folder in extraFolders { try? FileManager.default.removeItem(at: folder) }
        try? FileManager.default.removeItem(at: root)
    }

    /// Makes a folder under the test's root. The root is inside the user's temp folder, which the
    /// default rules allow, so the tests that check a denied write pass no temp folders.
    func folder(_ name: String) throws -> URL {
        let url = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func run(
        _ rules: SandboxRules,
        _ script: String,
        _ arguments: String...,
        in directory: URL? = nil
    ) async throws -> ProcessOutput {
        let profile = try SandboxProfile(rules: rules).write(to: profiles, name: UUID().uuidString)
        return try await runProcess(
            URL(filePath: SandboxWrap.executable),
            SandboxWrap.arguments(profile: profile, executable: "/bin/sh", arguments: ["-c", script, "sh"] + arguments),
            in: directory,
            environment: gitEnvironment
        )
    }

    // The user's git config (signing, hooks, templates) must not decide whether a commit works.
    var gitEnvironment: [String: String] {
        [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": root.path(percentEncoded: false),
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "SandboxKit Tests",
            "GIT_AUTHOR_EMAIL": "tests@example.invalid",
            "GIT_COMMITTER_NAME": "SandboxKit Tests",
            "GIT_COMMITTER_EMAIL": "tests@example.invalid",
        ]
    }

    func git(_ arguments: String..., in directory: URL) async throws -> ProcessOutput {
        let output = try await runProcess(
            URL(filePath: "/usr/bin/git"),
            ["-c", "commit.gpgsign=false"] + arguments,
            in: directory,
            environment: gitEnvironment
        )
        if output.status != 0 {
            Issue.record("git \(arguments.joined(separator: " ")) failed: \(String(decoding: output.stderr, as: UTF8.self))")
        }
        return output
    }

    static let write = #"printf x > "$1""#

    @Test func aWriteInsideTheWorktreeSucceedsAndOneBesideItFails() async throws {
        let allowed = try folder("allowed")
        let sibling = try folder("sibling")
        let rules = SandboxProfile.worktreeRules(worktree: allowed, gitDirectory: nil, temporaryDirectories: [])

        let inside = try await run(rules, Self.write, allowed.appending(path: "file").path)
        #expect(inside.status == 0)
        #expect(FileManager.default.fileExists(atPath: allowed.appending(path: "file").path))

        // Fails without the deny rule, since (allow default) would let this write through.
        let beside = try await run(rules, Self.write, sibling.appending(path: "file").path)
        #expect(beside.status != 0)
        #expect(String(decoding: beside.stderr, as: UTF8.self).contains("Operation not permitted"))
        #expect(!FileManager.default.fileExists(atPath: sibling.appending(path: "file").path))
    }

    @Test func aSymlinkInsideTheWorktreeDoesNotLeadOut() async throws {
        let allowed = try folder("allowed")
        let outside = try folder("outside")
        try FileManager.default.createSymbolicLink(at: allowed.appending(path: "link"), withDestinationURL: outside)
        let rules = SandboxProfile.worktreeRules(worktree: allowed, gitDirectory: nil, temporaryDirectories: [])

        let output = try await run(rules, Self.write, allowed.appending(path: "link/file").path)
        #expect(output.status != 0)
        #expect(!FileManager.default.fileExists(atPath: outside.appending(path: "file").path))
    }

    @Test func aWorktreeWhosePathNeedsEscapingWorks() async throws {
        let allowed = try folder(#"with space "quoted" \back"#)
        let sibling = try folder("with space")
        let rules = SandboxProfile.worktreeRules(worktree: allowed, gitDirectory: nil, temporaryDirectories: [])

        #expect(try await run(rules, Self.write, allowed.appending(path: "file").path).status == 0)
        #expect(try await run(rules, Self.write, sibling.appending(path: "file").path).status != 0)
    }

    @Test func aWorktreeThatDoesNotExistYetIsWritableOnceMade() async throws {
        let allowed = root.appending(path: "later/worktree")
        let rules = SandboxProfile.worktreeRules(worktree: allowed, gitDirectory: nil, temporaryDirectories: [])
        try FileManager.default.createDirectory(at: allowed, withIntermediateDirectories: true)

        #expect(try await run(rules, Self.write, allowed.appending(path: "file").path).status == 0)
    }

    @Test func aShellCanUseTheTerminalDevices() async throws {
        let allowed = try folder("allowed")
        let rules = SandboxProfile.worktreeRules(worktree: allowed, gitDirectory: nil, temporaryDirectories: [])

        let output = try await run(rules, "echo quiet > /dev/null && echo out > /dev/stdout && echo err > /dev/fd/2")
        #expect(output.status == 0)
        #expect(output.text == "out")
        #expect(String(decoding: output.stderr, as: UTF8.self) == "err\n")
    }

    @Test func theDefaultRulesAllowTheUserTempFolder() async throws {
        let allowed = try folder("allowed")
        let rules = SandboxProfile.worktreeRules(worktree: allowed, gitDirectory: nil)
        let scratch = try folder("scratch")

        #expect(try await run(rules, Self.write, scratch.appending(path: "file").path).status == 0)
    }

    @Test func aCommitInALinkedWorktreeNeedsTheMainGitDirectory() async throws {
        let repo = try folder("repo")
        _ = try await git("init", "-q", "-b", "main", in: repo)
        try "a\n".write(to: repo.appending(path: "a.txt"), atomically: true, encoding: .utf8)
        _ = try await git("add", "-A", in: repo)
        _ = try await git("commit", "-q", "-m", "first", in: repo)
        let worktree = root.appending(path: "worktree")
        _ = try await git("worktree", "add", "-q", "-b", "feature", worktree.path, in: repo)
        let commonDir = try await git("rev-parse", "--path-format=absolute", "--git-common-dir", in: worktree).text
        let before = try await git("rev-parse", "feature", in: repo).text

        let commit = #"printf b > b.txt && git add -A && git -c commit.gpgsign=false commit -q -m second"#

        let unbounded = SandboxProfile.worktreeRules(worktree: worktree, gitDirectory: nil, temporaryDirectories: [])
        let denied = try await run(unbounded, commit, in: worktree)
        #expect(denied.status != 0)
        #expect(try await git("rev-parse", "feature", in: repo).text == before)

        let bounded = SandboxProfile.worktreeRules(
            worktree: worktree,
            gitDirectory: URL(filePath: commonDir),
            temporaryDirectories: []
        )
        let allowed = try await run(bounded, commit, in: worktree)
        #expect(allowed.status == 0, "\(String(decoding: allowed.stderr, as: UTF8.self))")
        #expect(try await git("rev-parse", "feature", in: repo).text != before)
        #expect(try await git("log", "-1", "--format=%s", "feature", in: repo).text == "second")
    }

    // MARK: Sockets

    /// A listening socket outside any sandbox. Never accepted from: a connect completes into the
    /// backlog, which is all these tests look at. Closed with the test's root.
    func listen(at path: String) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        try #require(path.utf8.count < MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(bound == 0, "bind \(path): \(String(cString: strerror(errno)))")
        try #require(Darwin.listen(fd, 8) == 0)
        listeners.append(fd)
    }

    /// A socket path short enough for `sun_path`, which the test's root under the temp folder is
    /// not. Under the temp folder anyway, and removed with the test.
    func socketFolder() throws -> URL {
        let temp = SandboxPath.resolvedPath(FileManager.default.temporaryDirectory)
        let url = URL(filePath: temp).appending(path: "sk-" + UUID().uuidString.prefix(8), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        extraFolders.append(url)
        return url
    }

    // zsh's own socket module, so the client is part of the system and not a tool that may be
    // missing.
    static let connect = #"zmodload zsh/net/socket && zsocket "$1""#

    func connect(_ rules: SandboxRules, to path: String) async throws -> ProcessOutput {
        let profile = try SandboxProfile(rules: rules).write(to: profiles, name: UUID().uuidString)
        return try await runProcess(
            URL(filePath: SandboxWrap.executable),
            SandboxWrap.arguments(profile: profile, executable: "/bin/zsh", arguments: ["-fc", Self.connect, "zsh", path])
        )
    }

    @Test func aDeniedSocketRefusesTheConnectionAndOneBesideItAccepts() async throws {
        let folder = try socketFolder()
        let denied = folder.appending(path: "control.sock").path
        let beside = folder.appending(path: "other.sock").path
        try listen(at: denied)
        try listen(at: beside)
        let allowed = try self.folder("allowed")
        var rules = SandboxProfile.worktreeRules(worktree: allowed, gitDirectory: nil, temporaryDirectories: [])
        rules.deniedSockets = [.literal(resolving: URL(filePath: denied))]

        // Both reachable without the rule, so a refusal below is the rule's doing.
        #expect(try await connect(SandboxRules(), to: denied).status == 0)
        let refused = try await connect(rules, to: denied)
        #expect(refused.status != 0)
        #expect(String(decoding: refused.stderr, as: UTF8.self).contains("operation not permitted"))
        #expect(try await connect(rules, to: beside).status == 0)
    }

    @Test func aSymlinkToADeniedSocketIsRefusedToo() async throws {
        let folder = try socketFolder()
        let denied = folder.appending(path: "control.sock")
        try listen(at: denied.path)
        // In a folder of its own, as one inside the worktree would be, but with a path short
        // enough to connect to.
        let link = try socketFolder().appending(path: "link.sock")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: denied)
        let rules = SandboxRules(deniedSockets: [.literal(resolving: denied)])

        #expect(try await connect(SandboxRules(), to: link.path).status == 0)
        #expect(try await connect(rules, to: link.path).status != 0)
    }

    // What `literal(resolving:)` is for: the kernel matches the real path, so a rule written with
    // the symlinked spelling would let every connection through.
    @Test func aRuleNamingTheSocketThroughASymlinkedFolderIsResolved() async throws {
        let folder = try socketFolder()
        let denied = folder.appending(path: "control.sock")
        try listen(at: denied.path)
        let linkedFolder = try self.folder("linked")
        try FileManager.default.removeItem(at: linkedFolder)
        try FileManager.default.createSymbolicLink(at: linkedFolder, withDestinationURL: folder)
        let spelled = linkedFolder.appending(path: "control.sock")

        #expect(try await connect(SandboxRules(deniedSockets: [.literal(spelled.path)]), to: denied.path).status == 0)
        #expect(try await connect(SandboxRules(deniedSockets: [.literal(resolving: spelled)]), to: denied.path).status != 0)
    }
}
