import ArchipelCore
import Foundation
import RemoteFolderKit
import Testing
import TestSupport
@testable import AgentKit

/// A launch on another machine may name nothing of this Mac.
struct MachineLaunchTests {
    static let agents: [any AgentAdapter] = AgentRegistry.builtIn.adapters

    private static let machine = UUID()
    private static let hook = RemotePath(machine: machine, absolutePath: "/home/it's me/.archipel-remote/archipel-hook")!
    private static let home = RemotePath(machine: machine, absolutePath: "/home/it's me")!

    private func context(_ id: String?) -> LaunchContext {
        LaunchContext(archipelSessionID: LaunchFixture.sessionID, agentSessionID: id, onMachine: Self.hook, home: Self.home)
    }

    private func id(for agent: any AgentAdapter) -> String {
        agent.id == "opencode" ? "ses_0123456789" : "6b1d8b39-2c7c-4f5e-9a3e-0f4c3b2a1d00"
    }

    private func commands(of agent: any AgentAdapter) -> [LaunchCommand] {
        let context = context(id(for: agent))
        return [agent.launchCommand(for: self.context(nil)), agent.launchCommand(for: context), agent.resumeCommand(for: context)].compactMap(\.self)
    }

    @Test func nothingOfThisMacIsInACommand() {
        let own = [NSHomeDirectory(), NSTemporaryDirectory(), "/Users/", "/.archipel-remote/\(Self.machine.uuidString.lowercased())", "archipel-remote://", "file://", ".app/"]
        for agent in Self.agents {
            for command in commands(of: agent) {
                #expect(Set(command.environment.keys).isSubset(of: ["ARCHIPEL_SESSION_ID", "ARCHIPEL_CLAUDE_HOOKS", "ARCHIPEL_HOOK_BIN"]), "\(agent.id)")
                #expect(command.environment["ARCHIPEL_SOCKET"] == nil)
                for text in [command.executable] + command.arguments + command.environment.values + (command.machineArguments ?? []) {
                    for place in own { #expect(!text.contains(place), "\(agent.id): \(place) in \(text)") }
                }
            }
        }
    }

    @Test func hooksRunTheHelperOnTheMachine() throws {
        let quoted = #"'/home/it'\''s me/.archipel-remote/archipel-hook'"#
        let claude = ClaudeAdapter().launchCommand(for: context(nil))
        let settings = try LaunchFixture.settings(after: "--settings", in: claude.arguments)
        #expect((settings["statusLine"] as? [String: Any])?["command"] as? String == quoted + " statusline")
        #expect(((settings["hooks"] as? [String: Any])?["Stop"] as? [[String: [[String: Any]]]])?.first?["hooks"]?.first?["command"] as? String == quoted)
        let codex = CodexAdapter().launchCommand(for: context(nil))
        #expect(codex.arguments.contains(#"notify=["/home/it's me/.archipel-remote/archipel-hook", "codex-notify"]"#))
        #expect(codex.arguments.contains { $0.hasPrefix("hooks.Stop=") && $0.contains("event codex-hooks") })
        #expect(OpenCodeAdapter().launchCommand(for: context(nil)).environment["ARCHIPEL_HOOK_BIN"] == Self.hook.absolutePath)
    }

    /// A Claude that does not know a hook opens with a warning about its settings, or ignores them all.
    @Test(arguments: [(String?.none, false), ("2.1.334", false), ("2.1.335", true), ("2.2.0", true), ("2.1.99", false)])
    func claudeIsAskedForInterruptionsOnlyWhereItKnowsThem(version: String?, asks: Bool) throws {
        var context = context(id(for: ClaudeAdapter()))
        context.agentVersion = version
        for command in [ClaudeAdapter().launchCommand(for: context), try #require(ClaudeAdapter().resumeCommand(for: context))] {
            let hooks = try LaunchFixture.settings(after: "--settings", in: command.arguments)["hooks"] as? [String: Any]
            #expect((hooks?["Interrupt"] != nil) == asks)
            #expect(hooks?["PostToolUseFailure"] != nil)
        }
    }

    @Test func aMachinesClaudeIsAskedForItsVersion() async throws {
        let found = "\u{1}archipel\u{1}/bin\0\0/bin/claude\0\0\0\u{1}end\u{1}"
        for (answer, version) in [("2.1.358 (Claude Code)\n", String?.some("2.1.358")), ("command not found", nil)] {
            let machine = ScriptedMachine.register { command in .printed(command.argv.contains("--version") ? answer : found) }
            #expect(try await AgentRegistry.builtIn.programs(on: machine).claudeVersion == version)
        }
    }

    /// Neither an installed plugin nor the user's list of them, both of which are on this Mac.
    @Test func openCodeGetsNoPluginOfThisMac() throws {
        let decoy = try RemoteDecoy()
        let plugin = OpenCodeAdapter.pluginDirectory(in: decoy.local)
        try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        try Data().write(to: plugin.appending(path: OpenCodeAdapter.pluginFileName))
        var context = context(nil)
        context.supportDirectory = decoy.local
        #expect(OpenCodeAdapter().launchCommand(for: context).environment["OPENCODE_CLI_CONFIG_CONTENT"] == nil)
        context.socketURL = LaunchFixture.socket
        #expect(OpenCodeAdapter().launchCommand(for: context).environment["ARCHIPEL_SOCKET"] == nil)
    }

    @Test func aShellIsTheOneOfTheMachine() {
        #expect(ShellAdapter().launchCommand(for: context(nil)).machineArguments == nil)
        #expect(ClaudeAdapter().launchCommand(for: context(nil)).machineArguments != nil)
    }

    @Test func theWorktreeIsNamedAsTheMachineSpellsIt() throws {
        let decoy = try RemoteDecoy()
        let place = WorktreeEnvironment(worktreePath: decoy.remote, rootPath: decoy.remote.appending(path: "a b/../b"), branch: "x")
        #expect(place.variables["ARCHIPEL_WORKTREE_PATH"] == RemotePath(decoy.remote)?.absolutePath)
        // Does not decode, and nothing is better than the path of the URL.
        #expect(place.variables["ARCHIPEL_ROOT_PATH"] == nil)
        #expect(place.variables["ARCHIPEL_BRANCH"] == "x")
    }

    // MARK: Really started

    private func start(_ command: LaunchCommand, on machine: PretendMachine) async throws -> RemoteCommandOutput {
        try await RemoteCommandRunners.run(
            RemoteCommand(try #require(command.machineArguments), environment: command.environment.mapValues { $0 }, timeout: nil), on: machine.id
        )
    }

    @Test func everyAgentStartsWithItsArguments() async throws {
        let machine = try await PretendMachine()
        try await machine.sh(#"""
            mkdir tools
            for a in claude codex opencode; do printf '#!/bin/sh\nfor a; do printf "%%s\\037" "$a"; done\n' > tools/$a; chmod +x tools/$a; done
            echo 'PATH="$HOME/tools:$PATH"; export PATH' > .profile
            """#)
        #expect(try await AgentRegistry.builtIn.programs(on: machine.id) == MachinePrograms(agents: ["claude", "codex", "opencode", "shell"], hasGit: true))
        for agent in Self.agents where !(agent is ShellAdapter) {
            // This Mac may have the real one, which must not start.
            let found = try await RemoteLoginShell.locate([agent.executableName], on: machine.id).programs
            try #require(found[agent.executableName] == machine.home + "/tools/" + agent.executableName)
            var command = agent.launchCommand(for: context(id(for: agent)))
            command.arguments += agent.initialPromptArguments("--fix 'this'\n\\ $HOME `id` \"now\"!")
            let output = try await start(command, on: machine)
            #expect(String(decoding: output.stdout, as: UTF8.self).split(separator: "\u{1F}", omittingEmptySubsequences: false).dropLast().map(String.init) == command.arguments)
        }
        #expect(try await start(LaunchCommand(executable: "no-agent-of-that-name", arguments: [], environment: [:]), on: machine).status == 127)
    }

    @Test func agentsThatAreMissingAreNotListed() async throws {
        let machine = ScriptedMachine.register { _ in .printed("\u{1}archipel\u{1}/bin\0\0/bin/claude\0\0\0\u{1}end\u{1}") }
        #expect(try await AgentRegistry.builtIn.programs(on: machine) == MachinePrograms(agents: ["claude", "shell"], hasGit: false))
    }

    @Test func aMachineIsAskedForItsAgentsAndNotThisMac() {
        let answered = UUID(), silent = UUID()
        var availability = AgentAvailability(onThisMac: ["claude", "shell"])
        availability.onMachines[answered] = MachinePrograms(agents: ["codex", "shell"], hasGit: true)
        #expect(availability.has("codex", on: answered) && !availability.has("claude", on: answered))
        #expect(availability.has("claude", on: nil) && !availability.has("codex", on: nil))
        #expect(availability.has("codex", on: silent) && availability.has("claude", on: silent))
    }

    @Test func scriptsRunInTheClosestShellThereIs() async throws {
        let machine = try await PretendMachine()
        let place = WorktreeEnvironment(worktreePath: try machine.url("a b"), rootPath: try machine.url(), branch: "x")
        let command = ScriptLaunch.command(script: "echo \"$ARCHIPEL_WORKTREE_PATH|$ARCHIPEL_BRANCH|$#\"; exit 5", context: context(nil), worktree: place)
        let output = try await start(command, on: machine)
        #expect(output.status == 5)
        #expect(String(decoding: output.stdout, as: UTF8.self) == "\(machine.home)/a b|x|0\n")
    }
}
