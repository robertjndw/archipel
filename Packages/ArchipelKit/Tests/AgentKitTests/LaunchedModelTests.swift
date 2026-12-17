import AgentKit
import Testing

struct LaunchedModelTests {
    private let claude = ClaudeAdapter()
    private let codex = CodexAdapter()

    @Test func readsTheLongFlagWithASeparateValue() {
        #expect(claude.launchedModel(in: ["--model", "opus", "--verbose"]) == "opus")
    }

    @Test func readsTheLongFlagWithAnEquals() {
        #expect(codex.launchedModel(in: ["--model=gpt-5.5"]) == "gpt-5.5")
    }

    @Test func readsTheShortFlag() {
        #expect(codex.launchedModel(in: ["-m", "gpt-5.5"]) == "gpt-5.5")
    }

    @Test func readsCodexsConfigOverride() {
        #expect(codex.launchedModel(in: ["-c", "model=gpt-5.5"]) == "gpt-5.5")
        #expect(codex.launchedModel(in: ["-c", "model=\"gpt-5.5\""]) == "gpt-5.5")
        #expect(codex.launchedModel(in: ["--config", "model='gpt-5.5'"]) == "gpt-5.5")
    }

    /// For Claude `-c` is `--continue`, which takes no value.
    @Test func onlyCodexReadsTheConfigOverride() {
        #expect(claude.launchedModel(in: ["-c", "model=gpt-5.5"]) == nil)
        #expect(OpenCodeAdapter().launchedModel(in: ["--config", "model=gpt-5.5"]) == nil)
    }

    @Test func ignoresOtherConfigKeys() {
        #expect(codex.launchedModel(in: ["-c", "model_reasoning_effort=high"]) == nil)
        #expect(codex.launchedModel(in: ["-c", "notify=[\"x\"]", "-m", "o3"]) == "o3")
    }

    @Test func theLastOneWins() {
        #expect(claude.launchedModel(in: ["--model", "opus", "-m", "sonnet"]) == "sonnet")
        #expect(codex.launchedModel(in: ["-m", "o3", "-c", "model=gpt-5.5"]) == "gpt-5.5")
        #expect(codex.launchedModel(in: ["-c", "model=gpt-5.5", "--model=o3"]) == "o3")
    }

    @Test func noModelGivesNil() {
        #expect(claude.launchedModel(in: []) == nil)
        #expect(claude.launchedModel(in: ["--verbose", "--resume", "abc"]) == nil)
    }

    @Test func aFlagWithoutAValueGivesNil() {
        #expect(claude.launchedModel(in: ["--model"]) == nil)
        #expect(claude.launchedModel(in: ["--model="]) == nil)
        #expect(codex.launchedModel(in: ["-c"]) == nil)
    }
}

struct LaunchedModelPromptTests {
    @Test func aPromptAfterTheSeparatorIsNotRead() {
        let prompt = "--model x"
        for adapter in [ClaudeAdapter() as any AgentAdapter, CodexAdapter()] {
            let arguments = ["--model", "opus"] + adapter.initialPromptArguments(prompt)
            #expect(adapter.launchedModel(in: arguments) == "opus")
            #expect(adapter.launchedModel(in: adapter.initialPromptArguments(prompt)) == nil)
        }
        let opencode = OpenCodeAdapter()
        #expect(opencode.launchedModel(in: ["--model=opus"] + opencode.initialPromptArguments("--model=x")) == "opus")
        #expect(opencode.launchedModel(in: opencode.initialPromptArguments("--model x")) == nil)
    }
}
