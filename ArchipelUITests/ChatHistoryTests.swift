import ArchipelCore
import XCTest

/// The conversations an agent keeps, listed under an empty chat and in the history panel. The
/// stand-in chat agent lists the ones started in the worktree, by their first prompt, and
/// `Sandbox.seedChatConversation(id:cwd:prompts:)` gives it some without any turns.
final class ChatHistoryTests: ArchipelUITestCase {
    private func openCodeChat() -> Session {
        Session(title: "OpenCode", agent: .opencode, interface: .acp)
    }

    /// Two conversations in the fixture's main checkout and an empty chat there, ready.
    private func launchWithPastConversations(_ stub: ChatAgentStub, in repository: FixtureRepository) throws {
        try sandbox.seedChatConversation(id: "ses_seed1", cwd: repository.url, prompts: ["alpha question"], updatedAt: Date(timeIntervalSinceNow: -120))
        try sandbox.seedChatConversation(id: "ses_seed2", cwd: repository.url, prompts: ["beta question"], updatedAt: Date(timeIntervalSinceNow: -60))
        try launch(with: repository.workspace(sessions: [openCodeChat()]), defaultAgent: "opencode")
        try waitForChatLaunch(1, of: stub)
        assertExists(chatComposer, "The chat should offer its composer once OpenCode is up.")
    }

    func testOpeningAPastConversationLoadsItIntoABlankChat() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let stub = try sandbox.installChatAgentStub()
        try launchWithPastConversations(stub, in: repository)

        assertExists(chatRecentRow("ses_seed1"), "An empty chat should list the earlier conversations.")
        assertExists(chatRecentRow("ses_seed2"), "Both conversations of this worktree should be listed.")

        let tabCount = tabs.count
        chatRecentRow("ses_seed1").click()
        // The blank chat has nothing to lose, so it starts again on the conversation instead of
        // opening a second tab.
        waitUntilChatAgentReceived("session/load", for: "ses_seed1", from: stub)
        assertExists(chatUserMessage("alpha question"), "The conversation's first prompt should show.")
        assertExists(chatAgentMessage(containing: "Echo: alpha question"), "Its reply should show too.")
        XCTAssertEqual(tabs.count, tabCount, "A blank chat should load the conversation in place.")
    }

    func testDeletingAConversationRemovesItFromTheAgent() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let stub = try sandbox.installChatAgentStub()
        try launchWithPastConversations(stub, in: repository)
        assertExists(chatRecentRow("ses_seed2"), "The conversations should be listed before the panel opens.")

        chooseMenu("Tab", "Conversation History…")
        assertExists(chatHistoryPanel, "Conversation History should open its panel over the composer.")
        assertExists(chatHistoryRow("ses_seed1"), "The panel should list the earlier conversations.")
        // Typing filters by title, which leaves the one to delete as the selected row.
        let search = chatHistorySearch
        assertExists(search, "The panel should have a search field.")
        search.click()
        app.typeText("beta")
        assertGone(chatHistoryRow("ses_seed1"), "The search should leave only what matches.")
        app.typeKey(.delete, modifierFlags: .command)
        assertExists(chatHistoryUndo, "A deleted conversation can be brought back for a few seconds.")
        XCTAssertTrue(try stub.received("session/delete").isEmpty, "The agent is told only once the undo window has passed or the panel closed.")

        app.typeKey(.escape, modifierFlags: [])
        assertGone(chatHistoryPanel, "Escape should close the panel.")
        waitUntilChatAgentReceived("session/delete", for: "ses_seed2", from: stub)
        XCTAssertFalse(stub.hasConversation("ses_seed2"), "The agent should no longer keep the conversation.")
        XCTAssertTrue(stub.hasConversation("ses_seed1"), "Only the deleted conversation should go.")
    }
}
