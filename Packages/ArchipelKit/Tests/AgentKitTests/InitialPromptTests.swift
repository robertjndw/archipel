import AgentKit
import Foundation
import Testing
import TestSupport

struct InitialPromptTests {
    private static let nasty = "it's \"quoted\"\nsecond line $(echo pwned) `echo pwned` $HOME \\n ; rm -rf x -- --model x"

    @Test func claudeAndCodexEndTheOptionsFirst() {
        #expect(ClaudeAdapter().initialPromptArguments("fix it") == ["--", "fix it"])
        #expect(CodexAdapter().initialPromptArguments("fix it") == ["--", "fix it"])
    }

    @Test func openCodeAttachesThePromptToItsOption() {
        #expect(OpenCodeAdapter().initialPromptArguments("fix it") == ["--prompt=fix it"])
    }

    @Test func aShellTakesNone() {
        #expect(ShellAdapter().initialPromptArguments("fix it").isEmpty)
    }

    /// Every word the adapter produces must reach the program exactly as written.
    @Test(arguments: [ClaudeAdapter() as any AgentAdapter, CodexAdapter(), OpenCodeAdapter()])
    func survivesTheShell(adapter: any AgentAdapter) async throws {
        let arguments = adapter.initialPromptArguments(Self.nasty)
        let command = LaunchCommand(executable: "/usr/bin/printf", arguments: ["%s\\0"] + arguments, environment: [:])
        let output = try await runProcess(URL(fileURLWithPath: "/bin/sh"), ["-c", command.shellCommandLine])
        let received = String(decoding: output.stdout, as: UTF8.self)
            .split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
        #expect(received == arguments)
    }
}
