import ArchipelCore
import XCTest

/// The conversations an agent keeps, listed under an empty chat, in the chat's history panel and,
/// for every other kind of tab, in the palette's History (Command-Y either way). The stand-in
/// chat agent lists the ones started in the worktree, by their first prompt, and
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

        chooseMenu("Go", "History…")
        assertExists(chatHistoryPanel, "In a chat, History should open its panel over the composer.")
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

    /// History is not part of the chat: it lists the worktree's conversations whatever tab is
    /// focused, and Return resumes one the way the agent's default interface does, which for
    /// OpenCode is its CLI in a terminal. The one stub serves both, since the chat is the CLI run
    /// with `acp`.
    func testHistoryListsAndResumesPastConversationsFromATerminalSession() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let stub = try sandbox.installChatAgentStub()
        try sandbox.seedChatConversation(id: "ses_seed1", cwd: repository.url, prompts: ["alpha question"], updatedAt: Date(timeIntervalSinceNow: -120))
        try sandbox.seedChatConversation(id: "ses_seed2", cwd: repository.url, prompts: ["beta question"], updatedAt: Date(timeIntervalSinceNow: -60))
        try launch(with: repository.workspace(sessions: [Session(title: "OpenCode", agent: .opencode)]), defaultAgent: "opencode")
        // The terminal session's own start.
        let first = try waitForLaunch(1, recordedIn: stub.launches)
        XCTAssertFalse(first.arguments.contains("acp"), "The seeded session is a terminal: \(first.arguments)")
        assertExists(tab("OpenCode"), "The seeded session should have a tab.")
        let tabCount = tabs.count

        app.typeKey("y", modifierFlags: .command)
        assertExists(paletteField, "Command-Y should open the palette in History mode.")
        // With no chat of the agent open, the app starts its ACP process only to list.
        assertExists(historyRow("ses_seed1"), "History should list the worktree's conversations from a terminal session.")
        assertExists(historyRow("ses_seed2"), "Every conversation of the worktree should be listed.")
        app.typeText("alpha")
        assertGone(historyRow("ses_seed2"), "The search should leave only what matches.")
        app.typeKey(.return, modifierFlags: [])

        assertGone(paletteField, "Opening a conversation closes the palette.")
        waitUntil("the CLI was started again to resume the conversation") {
            try AgentLaunch.all(in: stub.launches).contains { $0.argument(after: "--session") == "ses_seed1" && !$0.arguments.contains("acp") }
        }
        XCTAssertEqual(tabs.count, tabCount + 1, "The resumed conversation should open in a tab of its own.")
        waitUntil("the resumed session is saved as a terminal") {
            try sandbox.savedWorkspace().allSessions.map(\.interface) == [.terminal, .terminal]
        }
    }

    /// The palette's History deletes like the chat's panel does: at once on screen, and at the
    /// agent only when the undo window has passed or the list closed.
    func testDeletingFromHistoryInThePalette() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let stub = try sandbox.installChatAgentStub()
        try sandbox.seedChatConversation(id: "ses_seed1", cwd: repository.url, prompts: ["alpha question"], updatedAt: Date(timeIntervalSinceNow: -120))
        try sandbox.seedChatConversation(id: "ses_seed2", cwd: repository.url, prompts: ["beta question"], updatedAt: Date(timeIntervalSinceNow: -60))
        try launch(with: repository.workspace(), defaultAgent: "opencode")

        app.typeKey("y", modifierFlags: .command)
        assertExists(historyRow("ses_seed1"), "History should list the earlier conversations.")
        // Typing filters by title, which leaves the one to delete as the selected row.
        app.typeText("beta")
        assertGone(historyRow("ses_seed1"), "The search should leave only what matches.")
        app.typeKey(.delete, modifierFlags: .command)
        assertExists(historyUndo, "A deleted conversation can be brought back for a few seconds.")
        assertGone(historyRow("ses_seed2"), "The deleted conversation should leave the list at once.")
        XCTAssertTrue(try stub.received("session/delete").isEmpty, "The agent is told only once the undo window has passed or the palette closed.")

        app.typeKey(.escape, modifierFlags: [])
        assertGone(paletteField, "Escape should close the palette.")
        waitUntilChatAgentReceived("session/delete", for: "ses_seed2", from: stub)
        XCTAssertFalse(stub.hasConversation("ses_seed2"), "The agent should no longer keep the conversation.")
        XCTAssertTrue(stub.hasConversation("ses_seed1"), "Only the deleted conversation should go.")
    }

    func testAConversationOpenInATabIsSelectedNotOpenedTwice() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let stub = try sandbox.installChatAgentStub()
        try launchWithPastConversations(stub, in: repository)

        chatRecentRow("ses_seed1").click()
        waitUntilChatAgentReceived("session/load", for: "ses_seed1", from: stub)
        assertExists(chatUserMessage("alpha question"), "The conversation should load into the blank chat.")

        chooseMenu("File", "New Shell Session")
        assertExists(tab("Shell"), "The shell should open as a second tab.")
        waitUntil("the shell tab is selected") { self.tab("Shell").isSelected }
        let tabCount = tabs.count
        XCTAssertEqual(tabCount, 2, "The chat and the shell should be the only tabs.")

        app.typeKey("y", modifierFlags: .command)
        assertExists(paletteField, "Command-Y should open the palette in History mode.")
        assertExists(historyRow("ses_seed1"), "The conversation a tab holds is still listed.")
        app.typeText("alpha")
        assertGone(historyRow("ses_seed2"), "The search should leave only what matches.")
        app.typeKey(.return, modifierFlags: [])

        assertGone(paletteField, "Activating the row closes the palette.")
        waitUntil("the tab that holds the conversation is selected") { self.tabs.element(boundBy: 0).isSelected }
        XCTAssertEqual(tabs.count, tabCount, "A conversation a tab holds must not be opened a second time.")
        XCTAssertEqual(try stub.received("session/load").filter { $0.sessionId == "ses_seed1" }.count, 1, "The conversation should have been loaded only once.")
    }
}
