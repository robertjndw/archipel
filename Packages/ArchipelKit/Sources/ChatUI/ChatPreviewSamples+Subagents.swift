#if DEBUG
import ACPKit
import Foundation

/// Subagents the agent exposes as sessions of their own, for previews.
extension ChatPreviewSamples {
    static let subagentPrompt = "The login tests fail on CI about one run in ten. Find out why, and check the other suites while you're at it."

    static let subagentReply = """
    The flaky one is **`testLoginRetries`**. It waits a fixed 0.5 s for the retry, which a busy CI \
    runner sometimes misses. Waiting for the retry's completion instead passed 200 runs in a row.

    - `LoginViewModelTests`: fine
    - `SessionStoreTests`: fine
    """

    /// Steps of the kind a subagent looking into a flaky test takes; the last one runs while
    /// `running` is true.
    static func subagentSteps(running: Bool) -> [ToolCall] {
        let steps: [(String, ToolKind)] = [
            ("Search for \"testLoginRetries\"", .search),
            ("Read Tests/LoginTests/LoginViewModelTests.swift", .read),
            ("Read Sources/Login/LoginViewModel.swift", .read),
            ("git log --oneline -- Tests/LoginTests", .execute),
            ("Read Sources/Networking/Session.swift", .read),
            ("Search for \"retryDelay\"", .search),
            ("swift test --filter testLoginRetries", .execute),
            ("Read .github/workflows/ci.yml", .read),
        ]
        return steps.enumerated().map { index, step in
            let isLast = index == steps.count - 1
            return ToolCall(toolCallId: "step-\(index)", title: step.0, kind: step.1, status: running && isLast ? .inProgress : .completed)
        }
    }

    private static func announce(
        _ transcript: inout ChatTranscript, _ id: String, title: String, description: String? = nil, state: SubagentState, canCancel: Bool = true
    ) {
        transcript.apply(.subagent(SubagentUpdate(
            sessionId: id, title: .set(title), description: description.map { .set($0) } ?? .unchanged,
            capabilities: canCancel ? .set(SubagentCapabilities(cancel: true)) : .unchanged,
            state: .set(state)
        )), from: "preview")
    }

    private static func steps(_ transcript: inout ChatTranscript, of id: String, _ steps: [ToolCall]) {
        for step in steps {
            transcript.apply(.toolCall(step), from: id)
        }
    }

    private static var subagentConversationStart: ChatTranscript {
        var transcript = ChatTranscript()
        transcript.sessionID = "preview"
        transcript.apply(SessionSetup(modes: modes, configOptions: configOptions))
        transcript.appendUserPrompt([.text(subagentPrompt)])
        transcript.apply(.toolCall(searchCall), from: "preview")
        transcript.apply(.agentMessageChunk(ContentChunk(content: .text("I'll have a subagent dig into the test's history while I look at the code."), messageId: "sample-handoff")), from: "preview")
        return transcript
    }

    /// One subagent at work, the newest of its eight steps running.
    static var runningSubagentConversation: ChatTranscript {
        var transcript = subagentConversationStart
        announce(
            &transcript, "child-1", title: "Investigate the flaky login test",
            description: "Find out why testLoginRetries fails on CI about one run in ten, and suggest a fix.", state: .running
        )
        steps(&transcript, of: "child-1", subagentSteps(running: true))
        return transcript
    }

    /// One subagent waiting on the user to allow a command.
    static var askingSubagentConversation: ChatTranscript {
        var transcript = subagentConversationStart
        announce(&transcript, "child-1", title: "Investigate the flaky login test", state: .requiresAction)
        steps(&transcript, of: "child-1", Array(subagentSteps(running: false).prefix(3)))
        transcript.apply(.toolCall(subagentCommand), from: "child-1")
        return transcript
    }

    /// The command the asking subagent wants to run.
    static let subagentCommand = ToolCall(
        toolCallId: "child-test", title: "swift test --filter testLoginRetries", kind: .execute, status: .pending,
        rawInput: ["command": .string("swift test --filter testLoginRetries")]
    )

    /// The permission request that goes with `askingSubagentConversation`, and with the one
    /// subagent asking in `parallelSubagentsConversation`.
    static func subagentPermissionRequest(from id: String = "child-1") -> ChatPermissionRequest {
        ChatPermissionRequest(
            id: .int(20), options: permissionOptions, toolCall: subagentCommand,
            requestedToolCall: ToolCallUpdate(toolCallId: subagentCommand.toolCallId, title: subagentCommand.title),
            subagentID: id
        )
    }

    /// Five subagents started at once: three at work, one waiting on the user, one done.
    static var parallelSubagentsConversation: ChatTranscript {
        var transcript = subagentConversationStart
        let all = subagentSteps(running: false)
        let children: [(String, String, SubagentState, Int)] = [
            ("child-1", "Investigate the flaky login test", .running, 5),
            ("child-2", "Check the session store tests", .running, 3),
            ("child-3", "Review the CI workflow", .running, 2),
            ("child-4", "Reproduce the failure locally", .requiresAction, 3),
            ("child-5", "Look for other fixed sleeps", .idle(stopReason: .endTurn, error: nil), 6),
        ]
        for (id, title, state, _) in children {
            announce(&transcript, id, title: title, state: state)
        }
        for (id, _, state, count) in children {
            var shown = Array(all.prefix(count)).map { step in
                var step = step
                step.toolCallId = "\(id)-\(step.toolCallId)"
                return step
            }
            if state == .running, !shown.isEmpty { shown[shown.count - 1].status = .inProgress }
            steps(&transcript, of: id, shown)
        }
        transcript.apply(.toolCall(subagentCommand), from: "child-4")
        return transcript
    }

    /// A subagent that is done and answered, and the reply the agent built on it.
    static var finishedSubagentConversation: ChatTranscript {
        var transcript = subagentConversationStart
        announce(
            &transcript, "child-1", title: "Investigate the flaky login test",
            description: "Find out why testLoginRetries fails on CI about one run in ten, and suggest a fix.",
            state: .idle(stopReason: .endTurn, error: nil), canCancel: false
        )
        steps(&transcript, of: "child-1", subagentSteps(running: false))
        transcript.apply(.sessionMessage(SessionMessage(
            messageId: "child-reply", senderSessionId: .set("child-1"), recipientSessionId: .set("preview"),
            content: .set([.text(subagentReply)])
        )), from: "preview")
        transcript.apply(.agentMessageChunk(ContentChunk(
            content: .text("The retry test waited a fixed half second. I changed it to wait for the retry itself; it passed 200 runs in a row."),
            messageId: "sample-subagent-done"
        )), from: "preview")
        transcript.endTurn(.endTurn)
        return transcript
    }
}
#endif
