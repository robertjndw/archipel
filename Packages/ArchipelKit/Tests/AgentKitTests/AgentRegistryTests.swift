import AgentKit
import ArchipelCore
import Foundation
import Testing

struct AgentRegistryTests {
    let registry = AgentRegistry.builtIn

    @Test func builtIns() {
        #expect(registry.adapters.map(\.id) == ["claude", "codex", "opencode", "shell"])
        #expect(registry.adapter(id: "codex")?.executableName == "codex")
        #expect(registry.adapter(id: "nope") == nil)
    }

    @Test func unknownKindsRunAsAShell() {
        #expect(AgentKind.claude.adapter.id == "claude")
        #expect(AgentKind.codex.adapter.id == "codex")
        #expect(AgentKind(rawValue: "gone").adapter.id == "shell")
    }

    @Test(arguments: [("claude", "claude"), ("claude-statusline", "claude"), ("codex", "codex")])
    func routesHookSources(source: String, adapterID: String) {
        #expect(registry.adapter(forHookSource: source)?.id == adapterID)
    }

    @Test func unclaimedSourcesHaveNoAdapter() {
        #expect(registry.adapter(forHookSource: "gemini") == nil)
        #expect(registry.adapter(forHookSource: "shell") == nil)
        #expect(registry.adapter(forHookSource: "") == nil)
    }

    @Test(arguments: [
        ProcessLabel.label(name: "2.1.3", arguments: ["claude"]),
        ProcessLabel.label(name: "2.1.3", arguments: ["/Users/me/.local/bin/claude", "--resume"]),
        ProcessLabel.label(name: "node", arguments: ["node", "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"]),
    ])
    func claudeIsRecognisedByItsProcessLabel(label: String) {
        #expect(registry.adapter(forProcessLabel: label)?.id == "claude")
    }

    @Test(arguments: [
        "-zsh",
        ProcessLabel.label(name: "fish", arguments: ["/opt/homebrew/bin/fish", "-l"]),
        ProcessLabel.label(name: "node", arguments: ["node", "/srv/app/server.js"]),
        // Nobody has checked how a hand-started Codex labels itself or what its notifications say.
        ProcessLabel.label(name: "codex", arguments: ["codex"]),
        "",
    ])
    func otherProcessLabelsHaveNoAgent(label: String) {
        #expect(registry.adapter(forProcessLabel: label) == nil)
    }

    @Test func usageProviders() {
        #expect(registry.adapter(forUsage: UsageProvider(rawValue: "claude"))?.id == "claude")
        #expect(registry.adapter(forUsage: UsageProvider(rawValue: "codex"))?.id == "codex")
        #expect(registry.adapter(forUsage: UsageProvider(rawValue: "gone")) == nil)
        #expect(registry.usageReporters.map(\.id) == ["claude", "codex"])
    }

    @Test func readingsInStatusBarOrder() {
        func reading(_ id: String) -> ProviderUsage {
            ProviderUsage(provider: UsageProvider(rawValue: id), windows: [], updatedAt: .distantPast)
        }
        let readings = Dictionary(uniqueKeysWithValues: ["zeta", "codex", "gone", "claude"].map { (UsageProvider(rawValue: $0), reading($0)) })
        // Known providers in menu order, then whatever an agent the app no longer has left behind.
        #expect(registry.ordered(readings).map(\.provider.rawValue) == ["claude", "codex", "gone", "zeta"])
        #expect(registry.ordered([:]).isEmpty)
    }
}

struct LaunchCommandTests {
    @Test func shellCommandLineQuoting() {
        let command = LaunchCommand(
            executable: "/Applications/My App.app/bin/tool",
            arguments: ["--flag", "it's", "", "plain-value_1.0", #"{"a": "$HOME"}"#],
            environment: [:]
        )
        #expect(command.shellCommandLine
            == #"'/Applications/My App.app/bin/tool' --flag 'it'\''s' '' plain-value_1.0 '{"a": "$HOME"}'"#)
    }
}
