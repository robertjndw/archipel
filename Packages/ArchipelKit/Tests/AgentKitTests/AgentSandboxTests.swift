@testable import AgentKit
import Foundation
import SandboxKit
import Testing

/// What each agent adds for a session bounded to its worktree: the folders it writes outside it,
/// and the command line that keeps its own sandbox, which cannot run inside the app's, off.
private enum Fixture {
    static let home = URL(filePath: "/Users/archipel-test-home")
    static let temp = "/private/var/folders/xy/T"

    static func context(_ environment: [String: String] = [:]) -> SandboxContext {
        SandboxContext(worktree: URL(filePath: "/work/tree"), homeDirectory: home, environment: environment, userID: 501)
    }

    static func subpath(_ path: String) -> SandboxPath {
        .subpath(resolving: URL(filePath: path))
    }

    static func matches(_ pattern: String, _ path: String) throws -> Bool {
        let regex = try NSRegularExpression(pattern: pattern)
        return regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
    }
}

struct ClaudeSandboxTests {
    let claude = ClaudeAdapter()
    let sessionID = "0c5cbd2e-8f39-4b55-9d44-3a3d7f1a2b10"

    private var defaultRules: [SandboxPath] {
        [
            Fixture.subpath("\(Fixture.home.path)/.claude"),
            .regex("^" + SandboxPath.regexEscaped(SandboxPath.resolvedPath(Fixture.home) + "/.claude.json")),
            Fixture.subpath("\(Fixture.home.path)/Library/Caches/claude-cli-nodejs"),
        ]
    }

    @Test func withoutAConfigFolderClaudeWritesItsHomeFolderAndTheStateFileBesideIt() throws {
        #expect(claude.sandboxRules(for: Fixture.context()).writable == defaultRules)

        guard case let .regex(pattern) = defaultRules[1] else { Issue.record("not a regex"); return }
        let home = SandboxPath.resolvedPath(Fixture.home)
        for name in [".claude.json", ".claude.json.lock", ".claude.json.tmp.4242.9f3ab0"] {
            #expect(try Fixture.matches(pattern, "\(home)/\(name)"), "\(name)")
        }
        for path in ["\(home)/.claudeXjson", "\(home)/x/.claude.json", "/elsewhere\(home)/.claude.json"] {
            #expect(try !Fixture.matches(pattern, path), "\(path)")
        }
    }

    @Test func aConfigFolderReplacesBothTheHomeFolderAndTheStateFile() {
        let rules = claude.sandboxRules(for: Fixture.context(["CLAUDE_CONFIG_DIR": "/cfg/claude"])).writable
        #expect(rules == [
            Fixture.subpath("/cfg/claude"),
            Fixture.subpath("\(Fixture.home.path)/Library/Caches/claude-cli-nodejs"),
        ])
    }

    @Test func anEmptyOrRelativeConfigFolderFallsBackToTheDefault() {
        for value in ["", "relative/claude"] {
            #expect(claude.sandboxRules(for: Fixture.context(["CLAUDE_CONFIG_DIR": value])).writable == defaultRules, "\(value)")
        }
    }

    private func launched(resuming: Bool = false) throws -> LaunchCommand {
        let context = LaunchFixture.context(agentSessionID: sessionID)
        var command = try #require(resuming ? claude.resumeCommand(for: context, agentSessionID: sessionID) : claude.launchCommand(for: context))
        command.arguments += ["--model", "opus"] + claude.initialPromptArguments("--settings {} fix it")
        command.environment["CLAUDE_CODE_TMPDIR"] = "/users/own/tmp"
        return command
    }

    @Test func theBoundedLaunchTurnsTheSandboxOffInsideTheHookSettings() throws {
        for resuming in [false, true] {
            let command = try launched(resuming: resuming)
            let bounded = ClaudeAdapter.bounded(command, temporaryDirectory: Fixture.temp)

            let before = try LaunchFixture.settings(after: "--settings", in: command.arguments)
            let after = try LaunchFixture.settings(after: "--settings", in: bounded.arguments)
            #expect(before["sandbox"] == nil)
            #expect(Set(after.keys) == Set(before.keys).union(["sandbox"]))
            let hooksBefore = try #require(before["hooks"] as? [String: Any])
            let hooksAfter = try #require(after["hooks"] as? [String: Any])
            #expect(Set(hooksAfter.keys) == Set(ClaudeAdapter.hookEvents))
            #expect(NSDictionary(dictionary: hooksAfter).isEqual(to: hooksBefore))
            let statusBefore = try #require(before["statusLine"] as? [String: Any])
            let statusAfter = try #require(after["statusLine"] as? [String: Any])
            #expect(NSDictionary(dictionary: statusAfter).isEqual(to: statusBefore))
            #expect((after["sandbox"] as? [String: Any])?["enabled"] as? Bool == false)

            // One `--settings`, everything else where it was, the prompt untouched.
            #expect(bounded.arguments.filter { $0 == "--settings" }.count == 1)
            #expect(bounded.arguments.count == command.arguments.count)
            #expect(bounded.arguments.suffix(4) == ["--model", "opus", "--", "--settings {} fix it"])
            #expect(claude.launchedModel(in: bounded.arguments) == claude.launchedModel(in: command.arguments))
        }
    }

    @Test func theBoundedLaunchMovesClaudesTempFilesOverTheUsersOwnValue() throws {
        let command = try launched()
        let bounded = ClaudeAdapter.bounded(command, temporaryDirectory: Fixture.temp)
        #expect(bounded.environment["CLAUDE_CODE_TMPDIR"] == Fixture.temp)
        #expect(bounded.environment.filter { $0.key != "CLAUDE_CODE_TMPDIR" } == command.environment.filter { $0.key != "CLAUDE_CODE_TMPDIR" })
        #expect(bounded.executable == command.executable)
    }

    @Test func theBoundedLaunchIsIdempotent() throws {
        let once = ClaudeAdapter.bounded(try launched(), temporaryDirectory: Fixture.temp)
        #expect(ClaudeAdapter.bounded(once, temporaryDirectory: Fixture.temp) == once)
        #expect(claude.boundedLaunch(claude.boundedLaunch(try launched())) == claude.boundedLaunch(try launched()))
    }

    @Test func aSandboxSectionAlreadyThereKeepsItsOtherKeys() throws {
        let arguments = ClaudeAdapter.withoutOwnSandbox(["--settings={\"sandbox\":{\"enabled\":true,\"network\":{\"x\":1}}}", "--settings", "{}"])
        let settings = try #require(try JSONSerialization.jsonObject(with: Data(arguments[0].dropFirst("--settings=".count).utf8)) as? [String: Any])
        let sandbox = try #require(settings["sandbox"] as? [String: Any])
        #expect(sandbox["enabled"] as? Bool == false)
        #expect(sandbox["network"] as? [String: Int] == ["x": 1])
        // Only the first settings object is the app's.
        #expect(arguments[1...] == ["--settings", "{}"])
    }

    @Test func settingsThatAreAFileOrComeAfterTheOptionsGetTheirOwnFlagInFront() throws {
        let arguments = ClaudeAdapter.withoutOwnSandbox(["--settings", "/Users/me/s.json", "--", "--settings", "{}"])
        #expect(arguments.count == 7)
        #expect(arguments[0] == "--settings")
        let settings = try #require(try JSONSerialization.jsonObject(with: Data(arguments[1].utf8)) as? [String: Any])
        #expect((settings["sandbox"] as? [String: Any])?["enabled"] as? Bool == false)
        #expect(Array(arguments[2...]) == ["--settings", "/Users/me/s.json", "--", "--settings", "{}"])
    }

    @Test func aFullAccessLaunchKeepsItsOwnSandboxSettingAndTemp() throws {
        let command = claude.launchCommand(for: LaunchFixture.context(agentSessionID: sessionID))
        #expect(try LaunchFixture.settings(after: "--settings", in: command.arguments)["sandbox"] == nil)
        #expect(command.environment["CLAUDE_CODE_TMPDIR"] == nil)
        #expect(claude.acp?.environment["CLAUDE_CODE_TMPDIR"] == nil)
    }

    @Test func aBoundedChatGetsTheTempFolderAndTheSandboxOffForEachSession() throws {
        let support = try #require(claude.acp)
        #expect(support.boundedArguments.isEmpty)
        #expect(support.boundedEnvironment == BoundedLaunch.userTemporaryPath.map { ["CLAUDE_CODE_TMPDIR": $0] } ?? [:])

        let metaText = try #require(support.boundedSessionMeta)
        let meta = try #require(try JSONSerialization.jsonObject(with: Data(metaText.utf8)) as? [String: Any])
        let claudeCode = try #require(meta["claudeCode"] as? [String: Any])
        let options = try #require(claudeCode["options"] as? [String: Any])
        let extraArgs = try #require(options["extraArgs"] as? [String: Any])
        let settingsText = try #require(extraArgs["settings"] as? String)
        let settings = try #require(try JSONSerialization.jsonObject(with: Data(settingsText.utf8)) as? [String: Any])
        #expect(Set(settings.keys) == ["sandbox"])
        #expect((settings["sandbox"] as? [String: Any])?["enabled"] as? Bool == false)
    }
}

struct CodexSandboxTests {
    let codex = CodexAdapter()
    static let off = ["-s", "danger-full-access"]
    static let ask = ["-a", "on-request"]
    static let noDaemon = ["--no-daemon"]

    @Test func codexWritesItsHomeFolder() {
        #expect(codex.sandboxRules(for: Fixture.context()).writable == [Fixture.subpath("\(Fixture.home.path)/.codex")])
        #expect(codex.sandboxRules(for: Fixture.context(["CODEX_HOME": "/cfg/codex"])).writable == [Fixture.subpath("/cfg/codex")])
        for value in ["", "codex-home"] {
            #expect(codex.sandboxRules(for: Fixture.context(["CODEX_HOME": value])).writable == [Fixture.subpath("\(Fixture.home.path)/.codex")])
        }
    }

    @Test func freshAndResumedLaunchesGetTheSandboxOffAndAskOnRequest() throws {
        let fresh = codex.launchCommand(for: LaunchFixture.context(agentSessionID: nil))
        let bounded = codex.boundedLaunch(fresh)
        #expect(bounded.arguments == Self.off + Self.ask + Self.noDaemon + fresh.arguments)
        #expect(bounded.environment == fresh.environment)
        #expect(bounded.executable == fresh.executable)

        let thread = "0199a213-81c0-7800-8aa1-bbab2a035a53"
        let resumed = try #require(codex.resumeCommand(for: LaunchFixture.context(agentSessionID: thread), agentSessionID: thread))
        #expect(codex.boundedLaunch(resumed).arguments == ["resume"] + Self.off + Self.ask + Self.noDaemon + resumed.arguments.dropFirst())
    }

    /// `(preset arguments, what they become after the inserted options)`.
    static let cases: [(String, [String], [String])] = [
        ("short sandbox", ["-s", "read-only", "-m", "gpt-5"], off + ask + noDaemon + ["-m", "gpt-5"]),
        ("long sandbox", ["--sandbox", "workspace-write"], off + ask + noDaemon),
        ("attached long sandbox", ["--sandbox=read-only"], off + ask + noDaemon),
        ("attached short sandbox", ["-sread-only", "-s=workspace-write"], off + ask + noDaemon),
        ("already off", ["-s", "danger-full-access"], off + ask + noDaemon),
        ("sandbox config", ["-c", "sandbox_mode=\"read-only\"", "--config=sandbox_mode=x", "-csandbox_mode=y", "--config", " sandbox_mode = \"z\""], off + ask + noDaemon),
        ("other config kept", ["-c", "model=\"gpt-5\"", "-c", "sandbox_workspace_write.network_access=true"], off + ask + noDaemon + ["-c", "model=\"gpt-5\"", "-c", "sandbox_workspace_write.network_access=true"]),
        ("approval kept", ["-a", "never"], off + ["-a", "never"] + noDaemon),
        ("long approval kept", ["--ask-for-approval", "untrusted"], off + ["-a", "untrusted"] + noDaemon),
        ("attached approval kept", ["--ask-for-approval=never"], off + ["-a", "never"] + noDaemon),
        ("attached short approval kept", ["-anever"], off + ["-a", "never"] + noDaemon),
        ("last approval wins", ["-a", "never", "-a", "on-request"], off + ["-a", "on-request"] + noDaemon),
        ("approval config kept", ["-c", "approval_policy=\"never\""], off + noDaemon + ["-c", "approval_policy=\"never\""]),
        ("attached approval config kept", ["--config=approval_policy=never"], off + noDaemon + ["--config=approval_policy=never"]),
        ("full auto", ["--full-auto"], off + ask + noDaemon),
        ("approve for me", ["--approve-for-me", "-m", "o3"], off + ask + noDaemon + ["-m", "o3"]),
        ("bypass", ["--dangerously-bypass-approvals-and-sandbox"], noDaemon + ["--dangerously-bypass-approvals-and-sandbox"]),
        ("bypass with sandbox", ["-s", "read-only", "--dangerously-bypass-approvals-and-sandbox"], noDaemon + ["--dangerously-bypass-approvals-and-sandbox"]),
        ("bypass with approval", ["--dangerously-bypass-approvals-and-sandbox", "-a", "never"], ["-a", "never"] + noDaemon + ["--dangerously-bypass-approvals-and-sandbox"]),
        ("daemon once", ["--no-daemon", "--no-daemon"], off + ask + noDaemon),
        ("remote server", ["--remote", "ws://127.0.0.1:4500", "--remote=unix://"], off + ask + noDaemon),
        ("values that look like options", ["-m", "-s", "-i", "-a.png", "--profile", "-c"], off + ask + noDaemon + ["-m", "-s", "-i", "-a.png", "--profile", "-c"]),
        ("dangling sandbox", ["-s"], off + ask + noDaemon),
        ("dangling approval", ["-a"], off + ask + noDaemon),
        ("dangling config", ["-c"], off + ask + noDaemon + ["-c"]),
        ("prompt untouched", ["-s", "read-only", "--", "-s read-only -a never --no-daemon"], off + ask + noDaemon + ["--", "-s read-only -a never --no-daemon"]),
        ("prompt word untouched", ["--", "--full-auto"], off + ask + noDaemon + ["--", "--full-auto"]),
    ]

    @Test(arguments: cases.indices)
    func presetArgumentsEndWithTheSandboxOffOnce(_ index: Int) {
        let (name, preset, expected) = Self.cases[index]
        let rewritten = CodexBoundedArguments.rewrite(preset)
        #expect(rewritten == expected, "\(name)")
        #expect(CodexBoundedArguments.rewrite(rewritten) == rewritten, "\(name) is idempotent")
        let options = rewritten.prefix { $0 != "--" }
        #expect(options.filter { $0 == "danger-full-access" || $0 == "--dangerously-bypass-approvals-and-sandbox" }.count == 1, "\(name)")
    }

    @Test func theModelReadsTheSameAfterRewriting() {
        for preset in [["-m", "gpt-5"], ["-c", "model=\"o3\""], ["--model=gpt-5", "-s", "read-only"]] {
            let command = LaunchCommand(executable: "codex", arguments: ["resume"] + preset + ["0199a213-81c0-7800-8aa1-bbab2a035a53"], environment: [:])
            #expect(codex.launchedModel(in: codex.boundedLaunch(command).arguments) == codex.launchedModel(in: command.arguments))
        }
    }

    @Test func aBoundedChatStartsInTheOnlyModeThatRunsInsideTheSandbox() throws {
        let support = try #require(codex.acp)
        #expect(support.boundedEnvironment == ["INITIAL_AGENT_MODE": "agent-full-access"])
        #expect(support.boundedArguments.isEmpty)
        #expect(support.boundedSessionMeta == nil)
        #expect(!support.accessModes.values.joined().contains("agent-full-access"))
        #expect(support.environment["INITIAL_AGENT_MODE"] == nil)
    }
}

struct OpenCodeSandboxTests {
    let openCode = OpenCodeAdapter()

    @Test func openCodeWritesItsXDGFolders() {
        let home = Fixture.home.path
        let defaults = [
            Fixture.subpath("\(home)/.local/share/opencode"),
            Fixture.subpath("\(home)/.local/state/opencode"),
            Fixture.subpath("\(home)/.cache/opencode"),
        ]
        #expect(openCode.sandboxRules(for: Fixture.context()).writable == defaults)
        #expect(openCode.sandboxRules(for: Fixture.context([
            "XDG_DATA_HOME": "/x/data", "XDG_STATE_HOME": "/x/state", "XDG_CACHE_HOME": "/x/cache",
        ])).writable == [Fixture.subpath("/x/data/opencode"), Fixture.subpath("/x/state/opencode"), Fixture.subpath("/x/cache/opencode")])
        #expect(openCode.sandboxRules(for: Fixture.context(["XDG_DATA_HOME": "/x/data"])).writable == [Fixture.subpath("/x/data/opencode")] + defaults.dropFirst())
        #expect(openCode.sandboxRules(for: Fixture.context([
            "XDG_DATA_HOME": "", "XDG_STATE_HOME": "state", "XDG_CACHE_HOME": "./cache",
        ])).writable == defaults)
    }

    private func launched(resuming: Bool = false, preset: [String] = []) throws -> LaunchCommand {
        let sessionID = openCode.makePresetSessionID()
        let context = LaunchFixture.context(agentSessionID: sessionID)
        var command = try #require(resuming ? openCode.resumeCommand(for: context, agentSessionID: sessionID) : openCode.launchCommand(for: context))
        command.arguments += preset + openCode.initialPromptArguments("--server http://x --standalone")
        return command
    }

    /// The test that must never be loosened: without `--standalone` a bounded session's commands
    /// run in OpenCode's shared background service, outside the sandbox.
    @Test func everyBoundedTerminalLaunchRunsStandaloneFirst() throws {
        for resuming in [false, true] {
            let command = try launched(resuming: resuming, preset: ["--model", "anthropic/sonnet"])
            let bounded = OpenCodeAdapter.bounded(command, temporaryDirectory: Fixture.temp)
            #expect(bounded.arguments.first == "--standalone")
            #expect(bounded.arguments.filter { $0 == "--standalone" }.count == 1)
            #expect(Array(bounded.arguments.dropFirst()) == command.arguments)
            #expect(openCode.boundedLaunch(command).arguments.first == "--standalone")
        }
    }

    @Test func aServerFromThePresetIsDroppedAndStandaloneComesOnce() throws {
        let command = try launched(preset: ["--server", "http://127.0.0.1:4096", "--standalone", "--server=http://x", "-c"])
        let bounded = OpenCodeAdapter.bounded(command, temporaryDirectory: Fixture.temp)
        #expect(bounded.arguments == ["--standalone"] + command.arguments.prefix(1) + ["-c", "--prompt=--server http://x --standalone"])
    }

    @Test func optionsAfterTheEndOfOptionsAreLeftAlone() {
        let command = LaunchCommand(executable: "opencode", arguments: ["--", "--server", "x"], environment: [:])
        #expect(OpenCodeAdapter.bounded(command, temporaryDirectory: nil).arguments == ["--standalone", "--", "--server", "x"])
    }

    @Test func thePtySocketMovesIntoTheTempFolder() throws {
        let command = try launched()
        let bounded = OpenCodeAdapter.bounded(command, temporaryDirectory: Fixture.temp)
        #expect(bounded.environment["OPENCODE_PTY_SOCKET_DIR"] == Fixture.temp + "/opencode-pty")
        #expect(bounded.environment.filter { $0.key != "OPENCODE_PTY_SOCKET_DIR" } == command.environment)
    }

    @Test func theBoundedLaunchIsIdempotent() throws {
        let once = OpenCodeAdapter.bounded(try launched(preset: ["--server", "x"]), temporaryDirectory: Fixture.temp)
        #expect(OpenCodeAdapter.bounded(once, temporaryDirectory: Fixture.temp) == once)
    }

    @Test func aFullAccessLaunchUsesTheBackgroundServiceAsBefore() throws {
        let command = try launched()
        #expect(!command.arguments.contains("--standalone"))
        #expect(command.environment["OPENCODE_PTY_SOCKET_DIR"] == nil)
    }

    @Test func aBoundedChatMovesThePtySocketToo() throws {
        let support = try #require(openCode.acp)
        #expect(support.boundedArguments.isEmpty)
        #expect(support.boundedEnvironment == BoundedLaunch.userTemporaryPath.map { ["OPENCODE_PTY_SOCKET_DIR": $0 + "/opencode-pty"] } ?? [:])
        #expect(support.environment["OPENCODE_PTY_SOCKET_DIR"] == nil)
    }
}

struct ShellSandboxTests {
    @Test func aShellMayWriteItsHistoryAndNothingItRuns() {
        let shell = ShellAdapter()
        let command = LaunchCommand(executable: "/bin/zsh", arguments: ["-l"], environment: ["A": "b"])
        #expect(shell.boundedLaunch(command) == command)
        let home = Fixture.home.path
        let rules = shell.sandboxRules(for: Fixture.context())
        for file in [".zsh_history", ".zsh_history.LOCK", ".zsh_history.new", ".bash_history", ".bash_history-00123.tmp",
                     ".local/share/fish/fish_history", ".local/share/fish/fish_historyAbC123"] {
            #expect(BoundedLaunch.allowsWrite(to: "\(home)/\(file)", under: rules), "\(file)")
        }
        for file in [".zshrc", ".zshenv", ".zcompdump", ".bashrc", ".zsh_history.d/x", "sub/.zsh_history", ".config/fish/config.fish", ".local/share/fish/generated.fish"] {
            #expect(!BoundedLaunch.allowsWrite(to: "\(home)/\(file)", under: rules), "\(file)")
        }
    }

    @Test func aMovedHistoryIsFound() {
        let rules = ShellAdapter().sandboxRules(for: Fixture.context(["ZDOTDIR": "/cfg/zsh", "XDG_DATA_HOME": "/cfg/data"]))
        #expect(BoundedLaunch.allowsWrite(to: "/cfg/zsh/.zsh_history", under: rules))
        #expect(BoundedLaunch.allowsWrite(to: "/cfg/data/fish/fish_history", under: rules))
        #expect(!BoundedLaunch.allowsWrite(to: "/cfg/zsh/.zshrc", under: rules))
        #expect(!BoundedLaunch.allowsWrite(to: "\(Fixture.home.path)/.zsh_history", under: rules))
    }

    @Test func theUserTemporaryPathIsARealPathWithoutATrailingSlash() throws {
        let path = try #require(BoundedLaunch.userTemporaryPath)
        #expect(path.hasPrefix("/private/"))
        #expect(!path.hasSuffix("/"))
    }
}
