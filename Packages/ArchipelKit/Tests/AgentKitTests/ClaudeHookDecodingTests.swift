import AgentKit
import ArchipelCore
import Foundation
import Testing

/// Payloads shaped after the examples in the Claude Code hooks reference and the Codex
/// `notify` documentation.
enum Fixtures {
    static let common = #""session_id": "4f0c2a8e-9a51-4d3b-8c11-2b3f6f1e7a90", "transcript_path": "/Users/me/.claude/projects/x/4f0c.jsonl", "cwd": "/Users/me/project", "permission_mode": "default""#

    static let sessionStart = #"{\#(common), "hook_event_name": "SessionStart", "source": "startup", "model": "claude-opus-5"}"#
    static let userPromptSubmit = #"{\#(common), "hook_event_name": "UserPromptSubmit", "prompt": "Write a factorial function"}"#
    static let preToolUse = #"{\#(common), "hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": {"command": "npm test"}, "tool_use_id": "toolu_01ABC"}"#
    static let postToolUse = #"{\#(common), "hook_event_name": "PostToolUse", "tool_name": "Bash", "tool_input": {"command": "npm test"}, "tool_response": {}, "tool_use_id": "toolu_01ABC"}"#
    static let postToolUseFailure = #"{\#(common), "hook_event_name": "PostToolUseFailure", "tool_name": "Bash", "tool_input": {"command": "npm test"}, "tool_use_id": "toolu_01ABC", "error": "Exit code 1", "is_interrupt": false}"#
    static let interrupt = #"{\#(common), "hook_event_name": "Interrupt", "source": "user", "reason": "stop", "via": "terminal"}"#
    static let longCommand = "ls " + String(repeating: "a", count: 71)
    static let permissionRequest = #"{\#(common), "hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": {"command": "rm -rf node_modules"}, "permission_suggestions": []}"#
    static func notification(_ type: String) -> String {
        #"{\#(common), "hook_event_name": "Notification", "message": "Claude needs your permission", "title": "Permission needed", "notification_type": "\#(type)"}"#
    }
    static let stop = #"{\#(common), "hook_event_name": "Stop", "stop_hook_active": false, "last_assistant_message": "I've completed the refactoring.", "background_tasks": [], "session_crons": []}"#
    static let stopFailure = #"{\#(common), "hook_event_name": "StopFailure", "error": "rate_limit", "last_assistant_message": "API Error: Rate limit reached"}"#
    static let sessionEnd = #"{\#(common), "hook_event_name": "SessionEnd", "reason": "prompt_input_exit"}"#
    static let codexTurnComplete = #"{"type": "agent-turn-complete", "thread-id": "0199a213-81c0-7800-8aa1-bbab2a035a53", "turn-id": "12", "cwd": "/Users/me/project", "input-messages": ["Rename foo to bar"], "last-assistant-message": "Rename complete."}"#

    static let claudeSessionID = "4f0c2a8e-9a51-4d3b-8c11-2b3f6f1e7a90"
}

func payload(_ json: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
}

struct ClaudeHookDecodingTests {
    private func claude(_ json: String) throws -> DecodedHook {
        try #require(ClaudeAdapter().decodeHook(source: "claude", payload: payload(json), receivedAt: .now))
    }

    @Test(arguments: [
        (Fixtures.sessionStart, AgentEvent.sessionStarted),
        (Fixtures.userPromptSubmit, .promptSubmitted),
        (Fixtures.preToolUse, .toolStarted(call: "Bash: npm test")),
        (Fixtures.postToolUse, .toolFinished(call: "Bash: npm test")),
        (Fixtures.postToolUseFailure, .toolFinished(call: "Bash: npm test")),
        (Fixtures.interrupt, .turnInterrupted),
        (Fixtures.permissionRequest, .attentionRequested(.permission, message: "Bash: rm -rf node_modules")),
        (Fixtures.notification("permission_prompt"), .attentionReminder(.permission, message: "Claude needs your permission")),
        (Fixtures.notification("elicitation_dialog"), .attentionRequested(.question, message: "Claude needs your permission", namesCall: false)),
        (Fixtures.notification("elicitation_url_dialog"), .attentionRequested(.question, message: "Claude needs your permission", namesCall: false)),
        (Fixtures.notification("agent_needs_input"), .attentionRequested(.question, message: "Claude needs your permission", namesCall: false)),
        (Fixtures.stop, .turnFinished(message: "I've completed the refactoring.", subagents: [], tasks: [])),
        (Fixtures.stopFailure, .turnFailed(message: "API Error: Rate limit reached")),
    ])
    func claudeEvents(json: String, expected: AgentEvent) throws {
        let result = try claude(json)
        #expect(result.event == expected)
        #expect(result.agentSessionID == Fixtures.claudeSessionID)
        #expect(result.prompt == (expected == .promptSubmitted ? "Write a factorial function" : nil))
    }

    @Test func promptTextIsCutToTitleLength() throws {
        let long = String(repeating: "b", count: TitlePrompt.maxLength * 2)
        let result = try claude(#"{\#(Fixtures.common), "hook_event_name": "UserPromptSubmit", "prompt": "\#(long)"}"#)
        #expect(result.prompt?.count == TitlePrompt.maxLength)
        #expect(try claude(#"{\#(Fixtures.common), "hook_event_name": "UserPromptSubmit"}"#).prompt == nil)
    }

    @Test(arguments: [
        Fixtures.sessionEnd,
        Fixtures.notification("idle_prompt"),
        Fixtures.notification("auth_success"),
        Fixtures.notification("elicitation_complete"),
        #"{"session_id": "\#(Fixtures.claudeSessionID)", "hook_event_name": "SomethingNew"}"#,
        // Compacting restarts nothing, so the subagents of the running turn stay listed.
        #"{\#(Fixtures.common), "hook_event_name": "SessionStart", "source": "compact"}"#,
    ])
    func claudeEventsWithoutStatusMeaning(json: String) throws {
        let result = try claude(json)
        #expect(result.event == nil)
        #expect(result.agentSessionID != nil)
    }

    @Test func stopWithoutMessage() throws {
        let result = try claude(#"{"session_id": "abc", "hook_event_name": "Stop"}"#)
        #expect(result.event == .turnFinished(message: nil))
    }

    @Test func stopTellsSubagentsFromOtherBackgroundTasks() throws {
        let result = try claude(#"""
        {"session_id": "abc", "hook_event_name": "Stop", "background_tasks": [
            {"id": "b1", "type": "shell", "status": "running", "description": "build", "command": "make"},
            {"id": "m1", "type": "monitor", "status": "running", "description": "ci"},
            {"id": "a1", "type": "subagent", "status": "running", "description": "explore", "agent_type": "Explore"}
        ]}
        """#)
        #expect(result.event == .turnFinished(message: nil, subagents: ["a1"], tasks: [BackgroundTask(id: "b1", command: "make"), BackgroundTask(id: "m1")]))
    }

    @Test(arguments: [
        ("shell", BackgroundTask.Kind.command), ("monitor", .command), ("workflow", .job), ("cloud session", .job),
        ("MCP task", .job), ("something new", .job), ("teammate", .standing),
    ])
    func theTypeSaysHowATaskEnds(type: String, kind: BackgroundTask.Kind) throws {
        let result = try claude(#"{"session_id": "abc", "hook_event_name": "Stop", "background_tasks": [{"id": "t", "type": "\#(type)"}]}"#)
        #expect(result.event == .turnFinished(message: nil, subagents: [], tasks: [BackgroundTask(id: "t", kind: kind)]))
    }

    /// A failed turn doesn't list its running tasks, so they are read from the tool calls.
    @Test(arguments: [
        (#""tool_name": "Bash", "tool_input": {"command": "make"}, "tool_response": {"backgroundTaskId": "t"}"#,
         AgentEvent.backgroundTaskStarted(BackgroundTask(id: "t", command: "make"), call: "Bash: make")),
        (#""tool_name": "Monitor", "tool_input": {"command": "tail -f x"}, "tool_response": {"taskId": "t", "persistent": false}"#,
         .backgroundTaskStarted(BackgroundTask(id: "t", command: "tail -f x"), call: "Monitor: tail -f x")),
        (#""tool_name": "Workflow", "tool_response": {"status": "async_launched", "taskId": "t"}"#,
         .backgroundTaskStarted(BackgroundTask(id: "t", kind: .job), call: "Workflow")),
        (#""tool_name": "TaskUpdate", "tool_response": {"taskId": "1"}"#, .toolFinished(call: "TaskUpdate")),
        (#""tool_name": "Bash", "tool_response": {"stdout": "ok"}"#, .toolFinished(call: "Bash")),
        (#""tool_response": {}"#, .activity),
    ])
    func aToolCallSaysWhatItLeftRunning(fields: String, event: AgentEvent) throws {
        #expect(try claude(#"{"session_id": "abc", "hook_event_name": "PostToolUse", \#(fields)}"#).event == event)
    }

    /// Captured from Claude 2.1.357. The next hook is the prompt with the subagent's result.
    @Test func aBackgroundSubagentStillListedAtItsOwnStopReportsBack() throws {
        let result = try claude(#"""
        {"session_id": "abc", "hook_event_name": "SubagentStop", "agent_id": "a1", "agent_type": "general-purpose", "background_tasks": [
            {"id": "a1", "type": "subagent", "status": "running", "description": "explore", "agent_type": "general-purpose"}
        ]}
        """#)
        #expect(result.event == .subagentFinished(id: "a1", runningTasks: [], reportsBack: true))
    }

    @Test func aSubagentsBackgroundCommandIsToldFromItsOtherToolCalls() throws {
        let started = try claude(#"""
        {"session_id": "abc", "hook_event_name": "PostToolUse", "agent_id": "a1", "tool_name": "Bash",
         "tool_input": {"command": "make test", "run_in_background": true},
         "tool_response": {"stdout": "", "stderr": "", "interrupted": false, "backgroundTaskId": "b1"}}
        """#)
        #expect(started.event == .subagentActivity(id: "a1", startedTask: "b1", finishedCall: "Bash: make test"))
        let plain = try claude(#"""
        {"session_id": "abc", "hook_event_name": "PostToolUse", "agent_id": "a1", "tool_name": "Bash",
         "tool_response": {"stdout": "ok", "stderr": "", "interrupted": false}}
        """#)
        #expect(plain.event == .subagentActivity(id: "a1", finishedCall: "Bash"))
    }

    @Test func aSubagentStopSaysWhatTheSessionStillRuns() throws {
        let result = try claude(#"""
        {"session_id": "abc", "hook_event_name": "SubagentStop", "agent_id": "a1", "agent_type": "general-purpose", "background_tasks": [
            {"id": "b1", "type": "shell", "status": "running", "description": "tests", "command": "make test"},
            {"id": "a2", "type": "subagent", "status": "running", "description": "explore", "agent_type": "Explore"}
        ]}
        """#)
        #expect(result.event == .subagentFinished(id: "a1", runningTasks: ["b1"]))
    }

    @Test(arguments: [
        (#"{"session_id": "abc", "hook_event_name": "SubagentStart", "agent_id": "a1", "agent_type": "Explore"}"#, AgentEvent.subagentStarted(id: "a1")),
        (#"{"session_id": "abc", "hook_event_name": "SubagentStop", "agent_id": "a1", "agent_type": "Explore"}"#, .subagentFinished(id: "a1")),
        (#"{"session_id": "abc", "hook_event_name": "PreToolUse", "agent_id": "a1", "tool_name": "Read"}"#, .subagentActivity(id: "a1", startedCall: "Read")),
        // A failing subagent must not end its parent's turn.
        (#"{"session_id": "abc", "hook_event_name": "StopFailure", "agent_id": "a1", "error": "rate_limit"}"#, .subagentFinished(id: "a1")),
        // A subagent asking for approval still needs the user.
        (#"{"session_id": "abc", "hook_event_name": "PermissionRequest", "agent_id": "a1", "tool_name": "Bash"}"#, .attentionRequested(.permission, message: "Bash", subagent: "a1")),
        // The tools for another machine, and those of other servers. 74 columns still fit with the short name.
        (#"{"session_id": "abc", "hook_event_name": "PermissionRequest", "tool_name": "mcp__remote__Bash", "tool_input": {"command": "\#(Fixtures.longCommand)"}}"#, .attentionRequested(.permission, message: "Bash: \(Fixtures.longCommand)")),
        (#"{"session_id": "abc", "hook_event_name": "PermissionRequest", "tool_name": "mcp__remote__deploy"}"#, .attentionRequested(.permission, message: "mcp__remote__deploy")),
        (#"{"session_id": "abc", "hook_event_name": "PermissionRequest", "tool_name": "mcp__db__query"}"#, .attentionRequested(.permission, message: "mcp__db__query")),
    ])
    func subagentEvents(json: String, expected: AgentEvent) throws {
        #expect(try claude(json).event == expected)
    }

    /// Claude puts both through its permission hook. The end of the call says the same words, which is
    /// how the request is known to be answered.
    @Test(arguments: [
        (#""tool_name": "AskUserQuestion", "tool_input": {"questions": [{"question": "Which database?", "header": "DB"}, {"question": "And why?"}]}"#,
         AttentionReason.question, "Which database?"),
        (#""tool_name": "ExitPlanMode", "tool_input": {"plan": "Do it", "planFilePath": "/p.md"}"#, .permission, "Plan ready to review"),
    ])
    func questionsAndPlansSayWhatTheyWant(fields: String, reason: AttentionReason, message: String) throws {
        // Partial, so that no notification offers to answer either.
        #expect(try claude(#"{"session_id": "abc", "hook_event_name": "PermissionRequest", \#(fields)}"#).event
            == .attentionRequested(reason, message: message, isPartial: true))
        #expect(try claude(#"{"session_id": "abc", "hook_event_name": "PostToolUse", \#(fields)}"#).event == .toolFinished(call: message))
    }

    @Test func aFailedCallAnswersItsRequestUnlessTheTurnWasStopped() throws {
        let failed = #""hook_event_name": "PostToolUseFailure", "tool_name": "Bash", "tool_input": {"command": "make"}"#
        #expect(try claude(#"{"session_id": "abc", "agent_id": "a1", \#(failed)}"#).event == .subagentActivity(id: "a1", finishedCall: "Bash: make"))
        #expect(try claude(#"{"session_id": "abc", "is_interrupt": true, \#(failed)}"#).event == nil)
        #expect(try claude(#"{"session_id": "abc", "agent_id": "a1", "is_interrupt": true, \#(failed)}"#).event == nil)
    }

    @Test(arguments: [
        (Fixtures.sessionStart, HookLifecycle?.some(.started(source: "startup"))),
        (Fixtures.sessionEnd, .ended(reason: "prompt_input_exit")),
        (#"{"session_id": "abc", "hook_event_name": "SessionStart"}"#, .started(source: nil)),
        (#"{"session_id": "abc", "hook_event_name": "SessionEnd", "reason": ""}"#, .ended(reason: nil)),
        (Fixtures.stop, nil),
        (Fixtures.preToolUse, nil),
    ])
    func claudeLifecycle(json: String, expected: HookLifecycle?) throws {
        #expect(try claude(json).lifecycle == expected)
    }
}
