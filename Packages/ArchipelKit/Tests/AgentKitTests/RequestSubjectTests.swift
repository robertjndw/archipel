import AgentKit
import Testing

struct RequestSubjectTests {
    private func isAbout(_ summary: String, _ screen: String) throws -> Bool {
        let subject = try #require(RequestSubject(summary))
        return try #require(ApprovalPrompt.parse(screen: screen)).isAbout(subject)
    }

    /// A prompt as Claude draws it, under a line across the pane, with both calls in the transcript above.
    private func claude(_ lines: String...) -> String {
        """
        ⏺ Fetch(https://a.example)

        ⏺ Fetch(https://b.example)
          ⎿  Waiting…

        ────────────────────────────────────
         \(lines.joined(separator: "\n "))

         Do you want to proceed?
         ❯ 1. Yes
           2. No, and tell Claude what to do differently (esc)
        """
    }

    @Test func findsTheCommandThePromptShows() throws {
        #expect(try isAbout("Bash: rm -rf build", ApprovalPromptTests.claudeBash))
        #expect(try isAbout("Bash: rm -rf build", ApprovalPromptTests.codexCommand))
        #expect(try isAbout("Approval requested: rm -rf build", ApprovalPromptTests.codexCommand))
        #expect(try !isAbout("Bash: npm publish", ApprovalPromptTests.claudeBash))
        #expect(try !isAbout("Bash: npm publish", ApprovalPromptTests.codexCommand))
    }

    @Test func theOtherCallInTheTranscriptIsNotThePrompt() throws {
        let screen = claude("Fetch", "", "  https://a.example", "  Claude wants to fetch content from a.example")
        #expect(try isAbout("WebFetch: https://a.example", screen))
        #expect(try !isAbout("WebFetch: https://b.example", screen))
    }

    @Test func aCommandInsideAnotherIsNotTheSame() throws {
        #expect(try !isAbout("Bash: git status", claude("Bash command", "", "  cd build && git status", "  Look")))
        #expect(try !isAbout("Bash: git status", claude("Bash command", "", "  git status --short", "  Look")))
    }

    @Test func aNarrowPaneBreaksCommands() throws {
        let screen = claude("Bash command", "", "  npm run build -- --mode", "  production --out", "  Dir dist", "  Build it")
        #expect(try isAbout("Bash: npm run build -- --mode production --outDir dist", screen))
        #expect(try !isAbout("Bash: npm run build -- --mode production --outDir other", screen))
    }

    @Test func aFileIsKnownByAsMuchOfItsPathAsThereIs() throws {
        let screen = claude("Edit file", "  src/a/index.ts", "", "  1 - old", "  1 + new", "", "Do you want to make this edit to index.ts?")
        #expect(try isAbout("Edit: /w/app/src/a/index.ts", screen))
        #expect(try !isAbout("Edit: /w/app/src/b/index.ts", screen))
        #expect(try !isAbout("Edit: /w/app/src/a/main.ts", screen))
        #expect(try isAbout("Read: /Users/me/notes.md", claude("Read file", "", "  Read(~/notes.md)")))
    }

    @Test func aFetchNamesItsAddressBehindALabel() throws {
        let rule = String(repeating: "╌", count: 36)
        let screen = claude("Fetch · from the web-fetch agent", "Claude wants to fetch content from a.example", "", rule, "url: https://a.example/docs", "prompt: Summarize", rule)
        #expect(try isAbout("WebFetch: https://a.example/docs", screen))
        #expect(try !isAbout("WebFetch: https://a.example", screen))
        #expect(try !isAbout("WebFetch: https://b.example/docs", screen))
    }

    @Test func codexNamesTheFileItEditsAsTheDestination() throws {
        let screen = """
        • Edited src/index.ts (+1 -1)

          Would you like to make the following edits?

          Description: Apply proposed file edits
          Destination:
          /private/tmp/work/sr
          c/index.ts


        › 1. Yes, proceed (y)
          2. Yes, and don't ask again for these files (a)
          3. No, and tell Codex what to do differently (esc)

          Press enter to confirm or esc to cancel
        """
        #expect(try isAbout("Codex wants to edit src/index.ts", screen))
        #expect(try !isAbout("Codex wants to edit rc/index.ts", screen))
        #expect(try !isAbout("Codex wants to edit src/main.ts", screen))
        #expect(RequestSubject("Codex wants to edit 3 files") == nil)
    }

    @Test func aToolOfAServerIsKnownByItsNameOrItsArgument() throws {
        #expect(try isAbout("Bash: npm publish", claude("Tool use", "", #"  remote - Bash(command: "npm publish") (MCP)"#)))
        #expect(try !isAbout("Bash: npm publish", claude("Tool use", "", #"  remote - Bash(command: "npm publish --dry-run") (MCP)"#)))
        #expect(try isAbout("mcp__db__query", claude("Tool use", "", #"  db - query(sql: "select 1") (MCP)"#)))
        #expect(try !isAbout("mcp__db__drop", claude("Tool use", "", #"  db - query(sql: "select 1") (MCP)"#)))
    }

    @Test(arguments: [nil, "", "Claude needs your permission to use Bash", "Plan ready to review", ": x", "Bash: "])
    func aLineThatNamesNoCallIsNothingToLookFor(summary: String?) {
        #expect(RequestSubject(summary) == nil)
    }
}
