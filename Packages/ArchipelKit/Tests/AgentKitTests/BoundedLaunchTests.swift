import ArchipelCore
import Foundation
import RemoteFolderKit
import SandboxKit
import Testing
import TestSupport
@testable import AgentKit

/// Only what the bounded-launch rules need: it reads its folder from the session's environment,
/// the way the real adapters pick up `CLAUDE_CONFIG_DIR`.
private struct StubAdapter: AgentAdapter {
    let id = "stub"
    let displayName = "Stub"
    let symbolName = "terminal"
    let executableName = "stub"
    let hookSources: Set<String> = []
    var capabilities: AgentCapabilities { ShellAdapter().capabilities }

    func launchCommand(for context: LaunchContext) -> LaunchCommand {
        LaunchCommand(executable: "/bin/stub", arguments: [], environment: [:])
    }

    func resumeCommand(for context: LaunchContext, agentSessionID: String) -> LaunchCommand? { nil }
    func decodeHook(source: String, payload: [String: Any], receivedAt date: Date) -> DecodedHook? { nil }
    func attentionReason(forTerminalNotification body: String) -> AttentionReason? { nil }
    func makePresetSessionID() -> String { "" }
    func acceptsSessionID(_ id: String) -> Bool { true }
    func conversationTitle(fromTerminalTitle title: String) -> String? { nil }

    func sandboxRules(for context: SandboxContext) -> SandboxRules {
        var paths: [SandboxPath] = [.subpath("/stub/fixed")]
        if let dir = context.environment["X_CONFIG_DIR"] { paths.append(.subpath(dir)) }
        // A duplicate of a worktree rule, to prove the merge drops it.
        paths.append(.subpath(resolving: context.worktree))
        return SandboxRules(writable: paths)
    }
}

private func context(_ environment: [String: String] = [:]) -> SandboxContext {
    SandboxContext(
        worktree: URL(filePath: "/work/tree"),
        homeDirectory: URL(filePath: "/home/me"),
        environment: environment,
        userID: 501
    )
}

struct BoundedLaunchTests {
    private let profile = URL(filePath: "/support/profiles/session.sb")

    @Test func rulesStartWithTheWorktreeRulesThenTheAdaptersThenPackageManagersThenExtra() throws {
        let git = URL(filePath: "/repo/.git")
        let extra = SandboxRules(writable: [.literal("/extra/file")])
        let rules = try BoundedLaunch.rules(
            adapter: StubAdapter(),
            context: context(["X_CONFIG_DIR": "/cfg/stub"]),
            gitDirectory: git,
            extra: extra
        )

        let base = SandboxProfile.worktreeRules(worktree: URL(filePath: "/work/tree"), gitDirectory: git).writable
        #expect(Array(rules.writable.prefix(base.count)) == base)
        #expect(Array(rules.writable.dropFirst(base.count)) == [.subpath("/stub/fixed"), .subpath("/cfg/stub")]
            + PackageCaches.rules(for: context()).writable + [.literal("/extra/file")])
    }

    @Test func deniedSocketsAreResolvedLikeTheWritableRules() throws {
        let rules = try BoundedLaunch.rules(
            adapter: StubAdapter(),
            context: context(),
            gitDirectory: nil,
            deniedSockets: [URL(filePath: "/tmp/archipel-tests/control.sock")]
        )
        #expect(rules.deniedSockets == [.literal("/private/tmp/archipel-tests/control.sock")])
        #expect(try BoundedLaunch.rules(adapter: StubAdapter(), context: context(), gitDirectory: nil).deniedSockets.isEmpty)
    }

    @Test func theAdapterReceivesTheSessionContext() {
        let rules = StubAdapter().sandboxRules(for: context(["X_CONFIG_DIR": "/elsewhere"]))
        #expect(rules.writable.contains(.subpath("/elsewhere")))
        #expect(!StubAdapter().sandboxRules(for: context()).writable.contains(.subpath("/elsewhere")))
    }

    @Test func aRemoteWorktreeGetsNoRules() throws {
        let decoy = try RemoteDecoy()
        let context = SandboxContext(worktree: decoy.remote, homeDirectory: URL(filePath: "/home/me"), environment: [:], userID: 501)
        let error = BoundedLaunchError.remoteWorktree(RemoteFolderError())
        #expect(throws: error) { try BoundedLaunch.rules(adapter: StubAdapter(), context: context, gitDirectory: nil) }
        #expect(error.localizedDescription == RemoteFolderError().localizedDescription)
    }

    @Test func duplicatesAcrossTheThreeSourcesAreDropped() throws {
        let worktreeRule = SandboxPath.subpath(resolving: URL(filePath: "/work/tree"))
        let rules = try BoundedLaunch.rules(
            adapter: StubAdapter(),
            context: context(),
            gitDirectory: nil,
            extra: SandboxRules(writable: [worktreeRule, .subpath("/stub/fixed")])
        )
        #expect(rules.writable.filter { $0 == worktreeRule }.count == 1)
        #expect(rules.writable.filter { $0 == .subpath("/stub/fixed") }.count == 1)
    }

    @Test func builtInAdaptersAddTheirRulesAfterTheWorktreeRules() throws {
        let adapters: [any AgentAdapter] = [ClaudeAdapter(), CodexAdapter(), OpenCodeAdapter(), ShellAdapter()]
        let base = SandboxProfile.worktreeRules(worktree: URL(filePath: "/work/tree"), gitDirectory: nil)
        for adapter in adapters {
            #expect(
                try BoundedLaunch.rules(adapter: adapter, context: context(), gitDirectory: nil)
                    == base.merging(adapter.sandboxRules(for: context())).merging(PackageCaches.rules(for: context())),
                "\(adapter.id)"
            )
        }
    }

    @Test func wrapRunsTheCommandThroughSandboxExecWithTheEnvironmentUntouched() throws {
        let environment = ["PATH": "/usr/bin", "ARCHIPEL_SESSION_ID": "abc", "EMPTY": ""]
        let command = LaunchCommand(executable: "/bin/echo", arguments: ["a", "b c"], environment: environment)

        let wrapped = try BoundedLaunch.wrap(command, profile: profile)

        #expect(wrapped.executable == "/usr/bin/sandbox-exec")
        #expect(wrapped.arguments == ["-f", profile.path, "--", "/bin/echo", "a", "b c"])
        #expect(wrapped.environment == environment)
    }

    @Test func aRelativeExecutableIsRefused() {
        let command = LaunchCommand(executable: "claude", arguments: [], environment: [:])
        #expect(throws: BoundedLaunchError.relativeExecutable("claude")) {
            try BoundedLaunch.wrap(command, profile: profile)
        }
    }

    @Test func aCommandThatIsNeverWrappedStaysAsItIs() {
        let command = LaunchCommand(executable: "/bin/zsh", arguments: ["-l", "it's"], environment: ["A": "1"])
        let launched = ShellAdapter().boundedLaunch(command)
        #expect(launched == command)
        #expect(launched.shellCommandLine == command.shellCommandLine)
    }

    // MARK: Profile location

    @Test func theProfileMayNotLiveWhereTheBoundedProcessCanWrite() throws {
        let worktree = try Self.tempFolder("worktree")
        defer { try? FileManager.default.removeItem(at: worktree.deletingLastPathComponent()) }
        let rules = SandboxRules(writable: [.subpath(resolving: worktree)])

        let inside = worktree.appending(path: "profiles")
        #expect(throws: BoundedLaunchError.profileWritable(SandboxPath.resolvedPath(inside))) {
            try BoundedLaunch.writeProfile(rules, to: inside, name: "p")
        }
        #expect(!FileManager.default.fileExists(atPath: inside.appending(path: "p.sb").path))
    }

    @Test func aProfileOutsideTheWritableRulesIsWritten() throws {
        let worktree = try Self.tempFolder("worktree")
        let root = worktree.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let rules = SandboxRules(writable: [.subpath(resolving: worktree)])

        let file = try BoundedLaunch.writeProfile(rules, to: root.appending(path: "profiles"), name: "session")

        #expect(file.lastPathComponent == "session.sb")
        #expect(try String(contentsOf: file, encoding: .utf8) == SandboxProfile(rules: rules).text)
    }

    @Test func aWritableLiteralOnTheProfileFileRefusesItToo() throws {
        let root = try Self.tempFolder("worktree").deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "profiles")
        let target = SandboxPath.resolvedPath(directory.appending(path: "p.sb"))
        #expect(throws: BoundedLaunchError.profileWritable(target)) {
            try BoundedLaunch.writeProfile(SandboxRules(writable: [.literal(target)]), to: directory, name: "p")
        }
    }

    @Test func aProfileThatCannotBeWrittenIsReportedNotThrownRaw() throws {
        let root = try Self.tempFolder("worktree").deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let regularFile = root.appending(path: "file")
        try Data().write(to: regularFile)

        do {
            _ = try BoundedLaunch.writeProfile(SandboxRules(), to: regularFile.appending(path: "profiles"), name: "p")
            Issue.record("expected profileNotWritten")
        } catch {
            guard case let .profileNotWritten(reason) = error else {
                Issue.record("wrong error \(error)")
                return
            }
            #expect(!reason.isEmpty)
        }
    }

    @Test func allowsWriteMatchesPathBoundariesNotPrefixes() {
        let subpath = SandboxRules(writable: [.subpath("/a/b")])
        #expect(BoundedLaunch.allowsWrite(to: "/a/b", under: subpath))
        #expect(BoundedLaunch.allowsWrite(to: "/a/b/c/d", under: subpath))
        #expect(!BoundedLaunch.allowsWrite(to: "/a/bc", under: subpath))
        #expect(!BoundedLaunch.allowsWrite(to: "/a", under: subpath))
        #expect(BoundedLaunch.allowsWrite(to: "/anything", under: SandboxRules(writable: [.subpath("/")])))
    }

    @Test func allowsWriteMatchesALiteralOnlyExactly() {
        let literal = SandboxRules(writable: [.literal("/dev/null")])
        #expect(BoundedLaunch.allowsWrite(to: "/dev/null", under: literal))
        #expect(!BoundedLaunch.allowsWrite(to: "/dev/null/x", under: literal))
        #expect(!BoundedLaunch.allowsWrite(to: "/dev/nul", under: literal))
    }

    @Test func allowsWriteReadsRegexesAndTreatsABrokenOneAsAllowing() {
        let regex = SandboxRules(writable: [.regex("^/dev/ttys[0-9]+$")])
        #expect(BoundedLaunch.allowsWrite(to: "/dev/ttys004", under: regex))
        #expect(!BoundedLaunch.allowsWrite(to: "/dev/ttysX", under: regex))
        #expect(BoundedLaunch.allowsWrite(to: "/anywhere", under: SandboxRules(writable: [.regex("(")])))
        #expect(!BoundedLaunch.allowsWrite(to: "/anywhere", under: SandboxRules()))
    }

    /// A fresh `<root>/worktree` under the real temp folder; the caller removes the parent.
    private static func tempFolder(_ name: String) throws -> URL {
        let temp = SandboxPath.resolvedPath(FileManager.default.temporaryDirectory)
        let folder = URL(filePath: temp).appending(path: "BoundedLaunchTests-\(UUID().uuidString)/\(name)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

/// Same probe as `SandboxExecTests`: a process that is sandboxed already cannot apply a second
/// profile, so these runs would fail for a reason unrelated to the profile.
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
final class BoundedLaunchSandboxTests {
    let root: URL

    init() throws {
        let temp = SandboxPath.resolvedPath(FileManager.default.temporaryDirectory)
        root = URL(filePath: temp).appending(path: "BoundedLaunchSandboxTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    private func folder(_ name: String) throws -> URL {
        let url = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aBoundedShellSavesItsHistoryButNotItsStartupFile() async throws {
        let home = try folder("home")
        let context = SandboxContext(worktree: try folder("worktree"), homeDirectory: home, environment: [:])
        let rules = SandboxProfile.worktreeRules(worktree: context.worktree, gitDirectory: nil, temporaryDirectories: [])
            .merging(ShellAdapter().sandboxRules(for: context))
        let profile = try BoundedLaunch.writeProfile(rules, to: try folder("profiles"), name: "session")
        // -f reads no startup files, so the path is set the way /etc/zshrc does.
        let script = "HISTFILE=$HOME/.zsh_history; HISTSIZE=10; SAVEHIST=10; print -s remembered; fc -W; echo x > $HOME/.zshrc"
        let command = try BoundedLaunch.wrap(LaunchCommand(executable: "/bin/zsh", arguments: ["-f", "-i", "-c", script], environment: [:]), profile: profile)

        let output = try await runProcess(
            URL(filePath: command.executable), command.arguments, in: context.worktree, environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        )

        #expect(output.status != 0)
        #expect(try String(contentsOf: home.appending(path: ".zsh_history"), encoding: .utf8) == "remembered\n")
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: ".zshrc").path))
    }

    @Test func aWrappedCommandWritesInTheWorktreeButNotOutsideIt() async throws {
        let worktree = try folder("worktree")
        let outside = try folder("outside")
        let profiles = try folder("profiles")
        // The root sits in the user's temp folder, which the default rules allow, so pass none.
        let rules = SandboxProfile.worktreeRules(worktree: worktree, gitDirectory: nil, temporaryDirectories: [])
        let profile = try BoundedLaunch.writeProfile(rules, to: profiles, name: "session")

        func run(writing file: URL) async throws -> ProcessOutput {
            let command = LaunchCommand(
                executable: "/bin/sh",
                arguments: ["-c", #"echo x > "$1""#, "sh", file.path],
                environment: [:]
            )
            let wrapped = try BoundedLaunch.wrap(command, profile: profile)
            return try await runProcess(URL(filePath: wrapped.executable), wrapped.arguments, environment: ["PATH": "/usr/bin:/bin"])
        }

        let inside = worktree.appending(path: "file")
        #expect(try await run(writing: inside).status == 0)
        #expect(FileManager.default.fileExists(atPath: inside.path))

        let beside = outside.appending(path: "file")
        #expect(try await run(writing: beside).status != 0)
        #expect(!FileManager.default.fileExists(atPath: beside.path))
    }
}
