import AgentKit
import ArchipelCore
import ControlKit
import Foundation
import Testing

/// The per-agent facts the app used to keep in tables of its own, spelled out so an accidental
/// edit to an adapter shows up here.
struct AdapterStaticFactsTests {
    @Test(arguments: [
        ("claude", "https://docs.anthropic.com/en/docs/claude-code"),
        ("codex", "https://github.com/openai/codex"),
        ("opencode", "https://opencode.ai"),
    ])
    func installLinks(id: String, url: String) {
        #expect(AgentRegistry.builtIn.adapter(id: id)?.installURL == URL(string: url))
    }

    @Test func theShellHasNoInstallLink() {
        #expect(ShellAdapter().installURL == nil)
    }

    @Test func onlyClaudeCanWorkFromThisMac() {
        #expect(AgentRegistry.builtIn.adapters.filter(\.capabilities.canWorkFromThisMac).map(\.id) == ["claude"])
    }

    /// The command line can't see the adapters, so it has its own list of who reads skills.
    @Test func everyAgentThatTakesPromptsCanGetTheSkill() {
        let agents = AgentRegistry.builtIn.adapters.filter(\.capabilities.acceptsPrompts).map(\.id)
        #expect(Set(agents) == Set(SkillAgent.allCases.map(\.rawValue)))
    }

    @Test func onlyClaudeSeedsPresets() {
        let presets = ClaudeAdapter().defaultPresets
        #expect(presets.map(\.name) == ["Fable", "Opus", "Sonnet", "Haiku"])
        #expect(presets.map(\.arguments) == ["--model fable", "--model opus", "--model sonnet", "--model haiku"])
        #expect(presets.map(\.id.uuidString) == [
            "5A0F1C2E-3B4D-4E5F-8A6B-7C8D9E0F1A01",
            "5A0F1C2E-3B4D-4E5F-8A6B-7C8D9E0F1A02",
            "5A0F1C2E-3B4D-4E5F-8A6B-7C8D9E0F1A03",
            "5A0F1C2E-3B4D-4E5F-8A6B-7C8D9E0F1A04",
        ])
        #expect(presets.allSatisfy { $0.agentID == "claude" })
        #expect(CodexAdapter().defaultPresets.isEmpty)
        #expect(OpenCodeAdapter().defaultPresets.isEmpty)
        #expect(ShellAdapter().defaultPresets.isEmpty)
        #expect(LaunchPreset.defaults == presets)
    }

    @Test func accessModes() {
        #expect(ClaudeAdapter().acp?.accessModes == [
            .explore: ["default"], .readOnly: ["default"], .edit: ["auto", "acceptEdits"], .ask: ["default"],
        ])
        #expect(CodexAdapter().acp?.accessModes == [
            .explore: ["read-only"], .readOnly: ["read-only"], .edit: ["agent", "workspace-write"], .ask: ["read-only"],
        ])
        #expect(OpenCodeAdapter().acp?.accessModes == [
            .explore: ["plan"], .readOnly: ["plan"], .edit: ["build"],
        ])
    }

    @Test func effortTiers() {
        #expect(ClaudeAdapter().effortTiers == [
            .economy: .init(model: "sonnet", thoughtLevel: "low"),
            .balanced: .init(model: "opus", thoughtLevel: "medium"),
            .thorough: .init(model: "fable", thoughtLevel: "high"),
        ])
        let levelsOnly: [RunEffort: RunEffortProfile.Tier] = [
            .economy: .init(thoughtLevel: "low"),
            .balanced: .init(thoughtLevel: "medium"),
            .thorough: .init(thoughtLevel: "high"),
        ]
        #expect(CodexAdapter().effortTiers == levelsOnly)
        #expect(OpenCodeAdapter().effortTiers == levelsOnly)
        #expect(ShellAdapter().effortTiers.isEmpty)
    }

    @Test func theBuiltInEffortProfileHasOneRowPerAgentWithTiers() {
        let profile = RunEffortProfile.builtIn
        #expect(profile.tiers.keys.sorted() == ["claude", "codex", "opencode"])
        #expect(profile.tiers["claude"] == ClaudeAdapter().effortTiers)
        #expect(profile.tiers["codex"] == CodexAdapter().effortTiers)
        #expect(profile.tiers["opencode"] == OpenCodeAdapter().effortTiers)
    }
}
