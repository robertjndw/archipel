import Foundation

/// Offline fallback holding only the agents Archipel ships support for. It goes through the same
/// decoder as the live index, so the two cannot drift in shape. Refresh it from the real registry
/// when the pinned versions move, with every platform a chat can run on, here or on another machine.
public enum ACPBundledRegistry {
    public static var index: ACPRegistryIndex {
        let decoded = try? JSONDecoder().decode(ACPRegistryIndex.self, from: Data(json.utf8))
        return decoded ?? ACPRegistryIndex(agents: [])
    }

    static let json = #"""
    {
      "version": "1.0.0",
      "agents": [
        {
          "id": "claude-acp",
          "name": "Claude Agent",
          "version": "0.119.2",
          "description": "ACP wrapper for Anthropic's Claude",
          "repository": "https://github.com/agentclientprotocol/claude-agent-acp",
          "authors": ["Anthropic", "Zed Industries", "JetBrains"],
          "license": "proprietary",
          "distribution": {
            "binary": {
              "darwin-aarch64": {
                "archive": "https://github.com/agentclientprotocol/claude-agent-acp/releases/download/v0.119.2/claude-agent-acp-darwin-arm64.zip",
                "cmd": "./claude-agent-acp",
                "sha256": "0a17566de066e66845f328516ac9aa0bb9831c9abc3232efdf8762359d4ef294"
              },
              "darwin-x86_64": {
                "archive": "https://github.com/agentclientprotocol/claude-agent-acp/releases/download/v0.119.2/claude-agent-acp-darwin-x64.zip",
                "cmd": "./claude-agent-acp",
                "sha256": "f6fe77f61ccb7c2e723fcd554c1c244cdce3332d2817c32ccbc7a6eb61d52021"
              },
              "linux-aarch64": {
                "archive": "https://github.com/agentclientprotocol/claude-agent-acp/releases/download/v0.119.2/claude-agent-acp-linux-arm64.tar.gz",
                "cmd": "./claude-agent-acp",
                "sha256": "aabd21e155e23adcc9ee79eb832ea5da3f7a5abf163638472b762c7c2a47cf64"
              },
              "linux-aarch64-musl": {
                "archive": "https://github.com/agentclientprotocol/claude-agent-acp/releases/download/v0.119.2/claude-agent-acp-linux-arm64-musl.tar.gz",
                "cmd": "./claude-agent-acp",
                "sha256": "f608095ad8607143fdddb5b4ddb9153c0bebe5f8a3fa1f46e50aa973fe7000bf"
              },
              "linux-x86_64": {
                "archive": "https://github.com/agentclientprotocol/claude-agent-acp/releases/download/v0.119.2/claude-agent-acp-linux-x64.tar.gz",
                "cmd": "./claude-agent-acp",
                "sha256": "ab2a823c1f5d6c724b2fdea075ee8c7998f4a0507357d574c94f01cd71d36979"
              },
              "linux-x86_64-musl": {
                "archive": "https://github.com/agentclientprotocol/claude-agent-acp/releases/download/v0.119.2/claude-agent-acp-linux-x64-musl.tar.gz",
                "cmd": "./claude-agent-acp",
                "sha256": "1dcbdc0f06caa7123a9ce8fc17dbed25965ce3e2b8ca01cc40af0ded644d0fd8"
              }
            },
            "npx": { "package": "@agentclientprotocol/claude-agent-acp@0.119.2" }
          }
        },
        {
          "id": "codex-acp",
          "name": "Codex",
          "version": "2.17.0",
          "description": "ACP adapter for OpenAI's coding assistant",
          "repository": "https://github.com/agentclientprotocol/codex-acp",
          "authors": ["OpenAI", "JetBrains s.r.o", "Zed Industries"],
          "license": "Apache-2.0",
          "distribution": {
            "npx": { "package": "@agentclientprotocol/codex-acp@2.17.0" }
          }
        },
        {
          "id": "opencode",
          "name": "OpenCode",
          "version": "2.6.7",
          "description": "The open source coding agent",
          "repository": "https://github.com/anomalyco/opencode",
          "website": "https://opencode.ai",
          "authors": ["Anomaly"],
          "license": "MIT",
          "distribution": {
            "binary": {
              "darwin-aarch64": {
                "archive": "https://github.com/anomalyco/opencode/releases/download/v2.6.7/opencode-darwin-arm64.zip",
                "cmd": "./opencode",
                "args": ["acp"],
                "sha256": "d9e33dc8611784f98bfdf290a43fa3cd08c6c3da81e241bea583fe09c728ce51"
              },
              "darwin-x86_64": {
                "archive": "https://github.com/anomalyco/opencode/releases/download/v2.6.7/opencode-darwin-x64.zip",
                "cmd": "./opencode",
                "args": ["acp"],
                "sha256": "b13e35a091aa5660a878ec47f572665c954259de610bdcbbe8377f2a6ee9350c"
              },
              "linux-aarch64": {
                "archive": "https://github.com/anomalyco/opencode/releases/download/v2.6.7/opencode-linux-arm64.tar.gz",
                "cmd": "./opencode",
                "args": ["acp"],
                "sha256": "0dfa90d9c80b232d017b6d14432306e47ed491eb9e99efdf2a8c2b4e261ee184"
              },
              "linux-aarch64-musl": {
                "archive": "https://github.com/anomalyco/opencode/releases/download/v2.6.7/opencode-linux-arm64-musl.tar.gz",
                "cmd": "./opencode",
                "args": ["acp"],
                "sha256": "5395ecbc685f6ead39d783c8fbb9cbdd0fbbd09b6435283e1ca7cb15f96074cc"
              },
              "linux-x86_64": {
                "archive": "https://github.com/anomalyco/opencode/releases/download/v2.6.7/opencode-linux-x64.tar.gz",
                "cmd": "./opencode",
                "args": ["acp"],
                "sha256": "528ca8f31e1260ac12e3a1898227637fec5254fd0286f0b56dbe740b8ba87217"
              },
              "linux-x86_64-musl": {
                "archive": "https://github.com/anomalyco/opencode/releases/download/v2.6.7/opencode-linux-x64-musl.tar.gz",
                "cmd": "./opencode",
                "args": ["acp"],
                "sha256": "18c3cc58bf2b81da9722d435e7af45609d194b3a504dc2cbf5806785176451a6"
              }
            }
          }
        }
      ]
    }
    """#
}
