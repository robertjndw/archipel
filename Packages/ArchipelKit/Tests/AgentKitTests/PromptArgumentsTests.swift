import AgentKit
import Testing

struct PromptArgumentsTests {
    @Test func claudeAndCodexPutThePromptAfterADoubleDash() {
        #expect(ClaudeAdapter().promptArguments("Fix it") == ["--", "Fix it"])
        #expect(CodexAdapter().promptArguments("Fix it") == ["--", "Fix it"])
    }

    @Test func aPromptStartingWithADashStaysAPositionalArgument() {
        #expect(ClaudeAdapter().promptArguments("-x --model y") == ["--", "-x --model y"])
        #expect(CodexAdapter().promptArguments("--help") == ["--", "--help"])
    }

    @Test func openCodeAttachesThePromptToItsOption() {
        #expect(OpenCodeAdapter().promptArguments("Fix it") == ["--prompt=Fix it"])
        #expect(OpenCodeAdapter().promptArguments("-x") == ["--prompt=-x"])
    }

    @Test func newlinesAndQuotesAreLeftAsTheyAre() {
        let prompt = "Say \"ok\"\nand don't stop"
        #expect(ClaudeAdapter().promptArguments(prompt) == ["--", prompt])
        #expect(OpenCodeAdapter().promptArguments(prompt) == ["--prompt=\(prompt)"])
    }

    @Test func aShellTakesNoPrompt() {
        #expect(ShellAdapter().promptArguments("ls") == nil)
    }

    @Test func theLaunchedModelIgnoresWhatFollowsTheDoubleDash() {
        let claude = ClaudeAdapter(), codex = CodexAdapter()
        let prompt = claude.promptArguments("use --model x and -m y")!
        #expect(claude.launchedModel(in: ["--model", "opus"] + prompt) == "opus")
        #expect(claude.launchedModel(in: ["--settings", "{}"] + prompt) == nil)
        #expect(codex.launchedModel(in: ["-c", "model=gpt-5.5"] + ["--", "--model=z", "-c", "model=q"]) == "gpt-5.5")
    }

    @Test func theLaunchedModelStillReadsOptionsWithoutADoubleDash() {
        #expect(ClaudeAdapter().launchedModel(in: ["--verbose", "--model=opus"]) == "opus")
    }
}
