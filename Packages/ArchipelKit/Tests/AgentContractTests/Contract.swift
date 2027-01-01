import ACPKit
import ArchipelCore
import Foundation
import Testing

/// What the test has to know about one agent. Everything else goes through its adapter, as in the app.
struct Contract: Sendable, CustomTestStringConvertible {
    var name: String
    let agent: AgentKind
    let format: ModelAPI.Format
    /// How the agent's own tool for commands is called.
    let command: @Sendable (_ command: String) -> ModelAPI.Call
    /// Files in its home folder that point it at the stand-in, by their path in there.
    let files: @Sendable (_ port: UInt16, _ project: String) -> [String: String]
    var environment: @Sendable (_ port: UInt16) -> [String: String] = { _ in [:] }
    /// The user's own arguments, as from a preset.
    var arguments: [String] = []
    /// The option to choose in a menu that comes before the first prompt, and its number.
    var startOption: (label: String, number: String)?
    /// Presses Allow where the app can't, because it is a row of buttons.
    var allowKey: String?
    /// False where the agent doesn't run the app's hooks. Then only its notifications say something.
    var hasHooks = true

    var testDescription: String { name }

    static let all = [claude, codex, codexWithoutHooks, openCode]

    static let claude = Contract(
        name: "Claude Code", agent: .claude, format: .anthropic,
        command: { .init(tool: "Bash", input: ["command": .string($0), "description": "Make the file"]) },
        files: { _, project in
            [".claude.json": ModelAPI.text([
                "hasCompletedOnboarding": true, "theme": "dark", "customApiKeyResponses": ["approved": ["made-up-key"], "rejected": []],
                "projects": .object([project: ["hasTrustDialogAccepted": true]]),
            ])]
        },
        environment: { ["ANTHROPIC_API_KEY": "made-up-key", "ANTHROPIC_BASE_URL": "http://127.0.0.1:\($0)", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"] },
        arguments: ["--permission-mode", "default"]
    )

    static let codex = Contract(
        name: "Codex", agent: .codex, format: .responses,
        command: { .init(tool: "exec_command", input: ["cmd": .string($0), "sandbox_permissions": "require_escalated", "justification": "May I make the file?"]) },
        files: { port, project in
            [".codex/config.toml": """
            model = "stand-in"
            model_provider = "standin"
            check_for_update_on_startup = false
            [model_providers.standin]
            name = "Stand-in"
            base_url = "http://127.0.0.1:\(port)/v1"
            wire_api = "responses"
            env_key = "STANDIN_KEY"
            [projects."\(project)"]
            trust_level = "trusted"
            """]
        },
        environment: { _ in ["STANDIN_KEY": "made-up-key"] },
        arguments: ["-a", "on-request", "-s", "read-only"],
        startOption: ("Trust all and continue", "2")
    )

    static let codexWithoutHooks = {
        var contract = codex
        contract.startOption = ("Continue without trusting", "3")
        contract.hasHooks = false
        contract.name = "Codex, hooks not trusted"
        return contract
    }()

    static let openCode = Contract(
        name: "OpenCode", agent: .opencode, format: .chatCompletions,
        command: { .init(tool: "shell", input: ["command": .string($0), "description": "Make the file"]) },
        files: { port, _ in
            [".config/opencode/opencode.json": ModelAPI.text([
                "model": "standin/stand-in", "update": "disable",
                // Without these it would send the prompt to a free model online, or to one on this Mac.
                "policies": [
                    ["action": "provider.use", "resource": "*", "effect": "deny"], ["action": "provider.use", "resource": "standin", "effect": "allow"],
                ],
                "plugins": ["-opencode.provider.lmstudio", "-opencode.provider.ollama", "-opencode.provider.vllm"],
                "permissions": [["action": "shell", "resource": "*", "effect": "ask"]],
                "providers": ["standin": [
                    "name": "Stand-in", "package": "@opencode/ai/providers/openai-compatible",
                    "settings": ["baseURL": .string("http://127.0.0.1:\(port)/v1"), "apiKey": "made-up-key"],
                    "models": ["stand-in": [
                        "modelID": "stand-in", "capabilities": ["tools": true, "input": ["text"], "output": ["text"]],
                        "limit": ["context": 32768, "output": 8192],
                    ]],
                ]],
            ])]
        },
        environment: { _ in ["OPENCODE_DISABLE_FREE_MODELS": "1"] },
        // Its background service would outlive the test.
        arguments: ["--standalone"],
        allowKey: "\r"
    )
}
