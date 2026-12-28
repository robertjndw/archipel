import AgentKit
import Testing

struct PromptLineTests {
    @Test(arguments: [
        """
        ⏺ Done. The tests pass.

        ╭────────────────────────╮
        │ >                      │
        ╰────────────────────────╯
          ? for shortcuts
        """,
        """
        ⏺ Done.
        ────────────────────────
        ❯
        ────────────────────────
          ? for shortcuts
        """,
        "› ",
    ])
    func anEmptyPromptIsSeen(screen: String) {
        #expect(PromptLine.isEmpty(screen: screen))
    }

    @Test(arguments: [
        """
        ────────────────────────
        ❯ also delete the old
        ────────────────────────
        """,
        """
        ╭────────────────────────╮
        │ >                      │
        │   second line          │
        ╰────────────────────────╯
        """,
        // A placeholder reads like typed text.
        "› Ask Codex to do anything",
        "no prompt here",
        "",
    ])
    func anythingElseIsNotCalledEmpty(screen: String) {
        #expect(!PromptLine.isEmpty(screen: screen))
    }

    @Test func onlyTheLowestPromptCounts() {
        #expect(PromptLine.isEmpty(screen: "❯ fix the tests\n\n⏺ Done.\n\n❯ \n"))
        #expect(!PromptLine.isEmpty(screen: "❯ \n\n⏺ Done.\n\n❯ fix\n"))
    }
}
