import ArchipelCore
import Testing

struct TitlePromptTests {
    @Test(arguments: [
        ("Add a cache to the API client", true),
        ("  fix the login crash  ", true),
        ("hi", false),
        ("continue", false),
        ("go on", false),
        ("", false),
        ("/review the whole branch please", false),
        ("!git status --short now", false),
    ])
    func canTitle(text: String, expected: Bool) {
        #expect(TitlePrompt.canTitle(text) == expected)
    }

    @Test func excerptTrimsAndCuts() {
        #expect(TitlePrompt.excerpt("  Fix it \n") == "Fix it")
        #expect(TitlePrompt.excerpt(" \n ") == nil)
        #expect(TitlePrompt.excerpt(nil) == nil)
        #expect(TitlePrompt.excerpt(42) == nil)
        #expect(TitlePrompt.excerpt(String(repeating: "x", count: 1000))?.count == TitlePrompt.maxLength)
    }
}
