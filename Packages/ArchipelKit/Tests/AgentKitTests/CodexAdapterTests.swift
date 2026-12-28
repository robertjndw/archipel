import AgentKit
import Foundation
import RemoteFolderKit
import Testing

struct CodexAdapterTests {
    let codex = CodexAdapter()

    @Test func freshAndResume() throws {
        let fresh = codex.launchCommand(for: LaunchFixture.context(agentSessionID: nil))
        #expect(fresh.executable == "codex")
        #expect(fresh.arguments == [
            "-c", #"notify=["/Applications/Archipel's Copy.app/Contents/Helpers/archipel-hook", "codex-notify"]"#,
            "-c", #"tui.notifications=["approval-requested", "plan-mode-prompt", "async-question"]"#,
            "-c", #"tui.notification_method="osc9""#,
            "-c", #"tui.notification_condition="always""#,
        ] + Self.hookArguments)
        #expect(!fresh.arguments.contains { $0.contains("hook-trust") })
        LaunchFixture.expectHookEnvironment(fresh)

        let thread = "0199a213-81c0-7800-8aa1-bbab2a035a53"
        let resumed = try #require(codex.resumeCommand(for: LaunchFixture.context(agentSessionID: thread)))
        #expect(resumed.arguments.first == "resume")
        #expect(resumed.arguments.last == thread)
        #expect(Array(resumed.arguments.dropFirst().dropLast()) == fresh.arguments)
    }

    /// The command is shell quoted first and TOML escaped second, so the space in the path is
    /// quoted for the shell and the whole command is one TOML string.
    static let hookCommand = "\"'/Users/me/Library/Application Support/Archipel/bin/archipel-hook' event codex-hooks\""

    static let hookEvents = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse",
        "Stop", "SubagentStart", "SubagentStop", "SessionEnd",
    ]

    static var hookArguments: [String] {
        hookEvents.flatMap { ["-c", "hooks.\($0)=[{hooks=[{type=\"command\",command=\(hookCommand)}]}]"] }
    }

    @Test func hookOverridesComeInAFixedOrder() {
        let command = codex.launchCommand(for: LaunchFixture.context(agentSessionID: nil))
        let events = command.arguments.compactMap { argument -> String? in
            guard argument.hasPrefix("hooks.") else { return nil }
            return String(argument.dropFirst("hooks.".count).prefix { $0 != "=" })
        }
        #expect(events == Self.hookEvents)
    }

    /// Every event is one more for the user to trust. The session log on this Mac says when a turn was
    /// interrupted; a machine's cannot be read.
    @Test func onlyAMachinesCodexIsAskedForInterruptions() throws {
        let machine = UUID()
        let hook = try #require(RemotePath(machine: machine, absolutePath: "/home/me/archipel-hook"))
        let home = try #require(RemotePath(machine: machine, absolutePath: "/home/me"))
        let command = codex.launchCommand(for: LaunchContext(archipelSessionID: LaunchFixture.sessionID, agentSessionID: nil, onMachine: hook, home: home))
        let events = command.arguments.filter { $0.hasPrefix("hooks.") }.map { String($0.dropFirst("hooks.".count).prefix { $0 != "=" }) }
        #expect(events == Self.hookEvents + ["Interrupt"])
    }

    @Test func hookCommandIgnoresTheBundlePath() {
        let command = codex.launchCommand(for: LaunchFixture.context(agentSessionID: nil))
        #expect(!command.arguments.filter { $0.hasPrefix("hooks.") }.contains { $0.contains("Archipel's Copy") })
    }

    /// The trust Codex records is bound to the hook command, so the token has to be exactly what the
    /// launch overrides run.
    @Test func trustTokenIsTheHookCommandOverTheStableLink() throws {
        let token = try #require(codex.hookTrustToken(link: LaunchFixture.stableHook))
        #expect(token == "'/Users/me/Library/Application Support/Archipel/bin/archipel-hook' event codex-hooks")
        #expect(token == CodexAdapter.hookCommand(link: LaunchFixture.stableHook))
        let command = codex.launchCommand(for: LaunchFixture.context(agentSessionID: nil))
        #expect(command.arguments.filter { $0.hasPrefix("hooks.") }.allSatisfy { $0.contains(Self.hookCommand) })
        #expect(codex.hookTrustToken(link: URL(fileURLWithPath: "/elsewhere/archipel-hook")) != token)
    }

    @Test func withoutAStableLinkOnlyTheFallbackIsInstalled() {
        let command = codex.launchCommand(for: LaunchFixture.context(agentSessionID: nil, stableHook: nil))
        #expect(!command.arguments.contains { $0.hasPrefix("hooks.") })
        #expect(command.arguments.count == 8)
    }

    @Test func chatSupport() throws {
        let acp = try #require(codex.acp)
        #expect(acp.registryID == "codex-acp")
        #expect(acp.launch == .registry(cliExecutableVariable: nil))
        #expect(acp.sharesConversationIDs)
        #expect(acp.environment.isEmpty)
    }

    @Test func capabilities() {
        let capabilities = codex.capabilities
        #expect(capabilities.sessionID == .reportedByHook)
        #expect(capabilities.lifecycle == .hooksOnceSeen)
        #expect(!capabilities.reportsLifecycleThroughHooks)
        #expect(capabilities.acceptsPrompts)
        #expect(capabilities.usage?.provider == CodexAdapter.usageProvider)
        #expect(capabilities.usage?.name == "Codex")
        #expect(capabilities.usage?.refresh != nil)
        #expect(!capabilities.reportsContextInTerminal)
        #expect(codex.transcriptReader != nil)
        #expect(capabilities.presetPlaceholder == "--model gpt-5")
        #expect(capabilities.settingsSections.map(\.rows.count) == [1])
        #expect(capabilities.settingsSections.first?.footer == nil)
        guard case .hookTrustStatus(_, let identifier)? = capabilities.settingsSections.first?.rows.first else {
            Issue.record("Codex's settings should show whether its hooks are trusted")
            return
        }
        #expect(identifier == "settings.codexHooks.status")
        #expect(codex.userSettingsHooks == nil)
        #expect(capabilities.tracksSubagents)
        #expect(codex.hookSources == ["codex", "codex-hooks"])
        #expect(codex.fallbackHookSources == ["codex"])
    }

    @Test func terminalNotificationsAreApprovalsOrQuestions() {
        #expect(codex.attentionReason(forTerminalNotification: "Approval requested: rm -rf build") == .permission)
        #expect(codex.attentionReason(forTerminalNotification: "Codex wants to edit a.swift") == .permission)
        #expect(codex.attentionReason(forTerminalNotification: "") == .permission)
        #expect(codex.attentionReason(forTerminalNotification: "Plan mode prompt: Implement this plan?") == .question)
        #expect(codex.attentionReason(forTerminalNotification: "Question: Which database?") == .question)
        // A command that happens to mention a question is still an approval.
        #expect(codex.attentionReason(forTerminalNotification: "Approval requested: echo Question: why") == .permission)
        #expect(codex.announcesPromptsInTerminal)
    }
}
