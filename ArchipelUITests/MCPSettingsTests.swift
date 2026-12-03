import XCTest

/// MCP servers defined once in Settings and handed to the chats of every agent. The stand-in chat
/// agent logs the servers `session/new` carried (`installChatAgentStub()`).
final class MCPSettingsTests: ArchipelUITestCase {
    private var settingsWindow: XCUIElement { app.windows.matching(identifier: "com_apple_SwiftUI_Settings_window").element(boundBy: 0) }

    private func openMCPSettings(file: StaticString = #filePath, line: UInt = #line) {
        app.typeKey(",", modifierFlags: .command)
        assertExists(settingsWindow, "⌘, should open Settings.", file: file, line: line)
        settingsWindow.toolbars.buttons["MCP Servers"].click()
        waitUntil("Settings shows MCP Servers", file: file, line: line) { self.settingsWindow.title == "MCP Servers" }
    }

    private func settingsControl(_ identifier: String) -> XCUIElement {
        settingsControl(identifier, in: settingsWindow)
    }

    func testAServerAddedInSettingsReachesANewChatAndStaysAfterARelaunch() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let stub = try sandbox.installChatAgentStub()
        try launch(with: repository.workspace(), defaultAgent: "opencode", arguments: preferringChat(for: "opencode"))

        openMCPSettings()
        settingsControl("settings.mcp.add").click()
        let name = settingsControl("settings.mcp.sheet.name")
        assertExists(name, "Add Server should open a sheet with the server's name.")
        name.click()
        app.typeText("notes")
        let command = settingsControl("settings.mcp.sheet.command")
        assertExists(command, "A server of the default type, Command, should ask for its command.")
        command.click()
        app.typeText("echo")
        let save = settingsControl("settings.mcp.sheet.save")
        waitUntil("the sheet takes the server") { save.isEnabled }
        save.click()
        assertGone(settingsControl("settings.mcp.sheet.name"), "Adding the server should close the sheet.")
        assertExists(settingsControl("settings.mcp.server.notes"), "The server should be listed.")

        app.typeKey("w", modifierFlags: .command)
        assertGone(settingsWindow, "⌘W should close Settings.")
        chooseMenu("File", "New OpenCode Session")
        try waitForChatLaunch(1, of: stub)
        assertExists(chatComposer, "A new session should open as a chat.")
        waitUntilChatAgentReceived("session/new", from: stub)
        XCTAssertEqual(try stub.received("session/new").first?.servers, ["notes:stdio"], "The chat should be started with the server from Settings.")

        quit()
        try launch(keepingState: true, defaultAgent: "opencode")
        openMCPSettings()
        assertExists(settingsControl("settings.mcp.server.notes"), "The server should still be listed after a relaunch.")
    }
}
