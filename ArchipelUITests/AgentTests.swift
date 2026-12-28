import ArchipelCore
import XCTest

/// The path an agent's status takes into the window: the app starts the agent with its hook helper
/// configured, the agent runs the helper on every event, and the helper reports to the app's socket.
/// A script stands in for Claude Code here; everything after it is the real thing.
final class AgentTests: ArchipelUITestCase {
    func testAgentStatusReachesTheWindowThroughTheHook() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let record = try sandbox.installAgentStub(named: "claude")
        try launch(with: repository.workspace())

        assertExists(agentsSummary, "The status bar should show the agents summary.")
        XCTAssertEqual(agentsStatus, "None working")

        mainWindow.buttons["Claude Code"].click()
        assertExists(tab("Claude Code"), "Starting the agent should open its tab.")
        waitUntil("the agent was started") { FileManager.default.fileExists(atPath: record.path) }
        var launch = try AgentLaunch(contentsOf: record)
        waitUntil("the agent's launch is written down in full") {
            launch = try AgentLaunch(contentsOf: record)
            return !launch.sessionID.isEmpty && launch.arguments.contains("--settings")
        }

        // What the app handed the agent: where it runs, which session it is, and the helper to call.
        // The terminal is handed the folder with a trailing slash.
        XCTAssertEqual(launch.workingDirectory.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                       repository.url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        XCTAssertEqual(launch.socket, sandbox.support.appending(path: "hook.sock").path)
        waitUntil("the session is saved under the id the agent was given") {
            try sandbox.savedWorkspace().allSessions.map(\.id.uuidString) == [launch.sessionID]
        }
        let settingsIndex = try XCTUnwrap(launch.arguments.firstIndex(of: "--settings"))
        let settings = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(launch.arguments[settingsIndex + 1].utf8)) as? [String: Any])
        let hooks = try XCTUnwrap(settings["hooks"] as? [String: Any])
        let stop = try XCTUnwrap(((hooks["Stop"] as? [[String: Any]])?.first?["hooks"] as? [[String: Any]])?.first)
        // Quoted for the shell the agent runs it in; these paths need no quotes.
        let hook = try XCTUnwrap(stop["command"] as? String)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: hook), "The agent was pointed at a hook helper that is not there: \(hook)")
        let conversation = try XCTUnwrap(launch.argument(after: "--session-id"))

        // Booting counts as working until the agent reports that it is up and waiting for a prompt.
        XCTAssertEqual(agentsStatus, "1 agent working")
        try sendHook(["hook_event_name": "SessionStart", "session_id": conversation], hook: hook, launch: launch)
        waitUntil("the window shows the agent idle at its prompt") { self.agentsStatus == "None working" }

        try sendHook(["hook_event_name": "UserPromptSubmit", "session_id": conversation], hook: hook, launch: launch)
        waitUntil("the window shows the agent working") { self.agentsStatus.contains("1 agent working") }
        // A first turn is what makes the conversation resumable, so its id is kept from here on.
        waitUntil("the conversation id is saved") {
            try sandbox.savedWorkspace().allSessions.first?.agentSessionID == conversation
        }

        try sendHook(["hook_event_name": "PermissionRequest", "session_id": conversation, "tool_name": "Bash"], hook: hook, launch: launch)
        waitUntil("the window shows the agent waiting for the user") { self.agentsStatus.contains("1 waiting for you") }
        assertExists(mainWindow.images["Needs your approval"], "The sidebar row should say what the agent is waiting for.")
        assertExists(mainWindow.staticTexts["Bash"], "The sidebar row should name the tool that needs approval.")

        try sendHook(["hook_event_name": "PostToolUse", "session_id": conversation], hook: hook, launch: launch)
        waitUntil("the window shows the agent working again") {
            self.agentsStatus.contains("1 agent working") && !self.agentsStatus.contains("waiting")
        }

        try sendHook(["hook_event_name": "Stop", "session_id": conversation, "last_assistant_message": "Done."], hook: hook, launch: launch)
        waitUntil("the finished turn is unread") { self.agentsStatus == "1 finished" }
        // Drawn as a dot, which is no image to the accessibility tree.
        assertExists(mainWindow.descendants(matching: .any)["Finished, unread"].firstMatch, "The sidebar row should show that a result is there.")

        try sendHook(["hook_event_name": "UserPromptSubmit", "session_id": conversation], hook: hook, launch: launch)
        waitUntil("the next turn has started") { self.agentsStatus.contains("1 agent working") }
        try sendHook(["hook_event_name": "StopFailure", "session_id": conversation, "last_assistant_message": "API Error"], hook: hook, launch: launch)
        assertExists(mainWindow.images["Stopped by an error"].firstMatch, "The sidebar row should say that the turn failed.")
        XCTAssertFalse(agentsStatus.contains("working"), "A failed turn is over.")
    }

    func testAQuestionAndAnInterruptionReachTheWindow() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let record = try sandbox.installAgentStub(named: "claude")
        try launch(with: repository.workspace())

        mainWindow.buttons["Claude Code"].click()
        waitUntil("the agent was started") { try !AgentLaunch(contentsOf: record).socket.isEmpty }
        let launch = try AgentLaunch(contentsOf: record)
        let hook = hookHelper.path
        try sendHook(["hook_event_name": "UserPromptSubmit", "session_id": "known"], hook: hook, launch: launch)
        try sendHook([
            "hook_event_name": "PermissionRequest", "session_id": "known", "tool_name": "AskUserQuestion",
            "tool_input": ["questions": [["question": "Which database?"]]],
        ], hook: hook, launch: launch)
        assertExists(mainWindow.images["Waiting for you"], "A question should not look like a request for approval.")
        assertExists(mainWindow.staticTexts["Which database?"], "The sidebar row should show the question.")

        try sendHook(["hook_event_name": "Interrupt", "session_id": "known", "source": "user", "reason": "stop"], hook: hook, launch: launch)
        waitUntil("the stopped turn is over and left no result") { self.agentsStatus == "None working" }
    }

    func testAHookForAnUnknownSessionIsIgnored() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let record = try sandbox.installAgentStub(named: "claude")
        try launch(with: repository.workspace())

        mainWindow.buttons["Claude Code"].click()
        waitUntil("the agent was started") { try !AgentLaunch(contentsOf: record).socket.isEmpty }
        var launch = try AgentLaunch(contentsOf: record)
        let hook = hookHelper.path
        let realSession = launch.sessionID

        // A session that was closed meanwhile, or another app's: the event has nowhere to go.
        launch.sessionID = UUID().uuidString
        try sendHook(["hook_event_name": "UserPromptSubmit", "session_id": "stranger"], hook: hook, launch: launch)
        // The real session's event is sent after it on the same socket, so once that one shows,
        // the stray one has been handled as well.
        launch.sessionID = realSession
        try sendHook(["hook_event_name": "PermissionRequest", "session_id": "known", "tool_name": "Bash"], hook: hook, launch: launch)

        waitUntil("the real session's event shows") { self.agentsStatus.contains("1 waiting for you") }
        XCTAssertFalse(agentsStatus.contains("working"), "The stray event must not have been applied to the session.")
    }
}
