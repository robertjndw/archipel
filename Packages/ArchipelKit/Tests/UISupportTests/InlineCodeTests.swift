import Foundation
import Testing
@testable import UISupport

struct InlineCodeTests {
    @Test func codeLosesItsBackticks() {
        let text = AttributedString(inlineCode: "Added `pending_changes` and `synced_at`.")
        #expect(String(text.characters) == "Added pending_changes and synced_at.")
        let code = text.runs.filter { $0.inlinePresentationIntent == .code }.map { String(text[$0.range].characters) }
        #expect(code == ["pending_changes", "synced_at"])
    }

    @Test(arguments: [
        "src/**/*.swift and tests/**/*.swift",
        "__init__.py and __main__",
        #"grep '\.swift'"#,
        "See [SyncEngine.swift](Sources/SyncEngine.swift:12)",
        "First line\n\n- one\n- two",
        "One ` alone",
        "```\nswift test\n```",
        "```swift test```",
        "",
    ])
    func everythingElseStaysAsTyped(_ typed: String) {
        #expect(String(AttributedString(inlineCode: typed).characters) == typed)
    }
}
