#if DEBUG
import ACPKit
import SwiftUI

// One preview per state the chat can be in. Preview sessions have no agent behind them, so
// sending and the settings do nothing, and Send stays disabled.

private let previewSize = CGSize(width: 900, height: 700)

@MainActor
private func chatPreview(
    _ session: ChatSession, width: CGFloat = previewSize.width, height: CGFloat = previewSize.height, terminal: Bool = true
) -> some View {
    var actions = ChatViewActions(restart: {}, startNewConversation: {}, close: {})
    if terminal { actions.signInInTerminal = { _ in } }
    return ChatView(session: session, actions: actions)
        .frame(width: width, height: height)
}

#Preview("Empty") {
    chatPreview(.preview(.empty))
}

#Preview("Empty, Dark") {
    chatPreview(.preview(.empty))
        .preferredColorScheme(.dark)
}

#Preview("Finished") {
    chatPreview(.preview(.finished))
}

#Preview("Finished, Dark") {
    chatPreview(.preview(.finished))
        .preferredColorScheme(.dark)
}

#Preview("Finished, Narrow") {
    chatPreview(.preview(.finished), width: 480)
}

#Preview("Streaming") {
    chatPreview(.preview(.streaming))
}

#Preview("Streaming, Live") {
    LiveStreamingPreview()
}

#Preview("Working, a Minute In") {
    let session = ChatSession.preview(.streaming)
    session.viewState.setTurnClock(TurnClock(turn: 0, elapsed: 72))
    return chatPreview(session)
}

#Preview("Waiting for Its Machine") {
    let session = ChatSession.preview(.finished)
    session.isMachineReachable = false
    return chatPreview(session)
}

#Preview("Replying on Its Own") {
    chatPreview(ChatPreviewScenes.unpromptedReply)
}

#Preview("Working Status") {
    VStack(alignment: .leading, spacing: 0) {
        WorkingStatusLine(phrase: WorkingStatus.working, anchor: .now)
        WorkingStatusLine(phrase: WorkingStatus.thinking, anchor: .now.addingTimeInterval(-8))
        WorkingStatusLine(phrase: "Reading ChatTranscriptView.swift", anchor: .now.addingTimeInterval(-72))
        WorkingStatusLine(phrase: "Running swift build -c release --product archipel-hook", anchor: .now.addingTimeInterval(-3840))
        WorkingStatusLine(phrase: WorkingStatus.stopping, anchor: nil)
    }
    .padding(20)
    .frame(width: 360, alignment: .leading)
    .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Find") {
    let session = ChatSession.preview(.finished)
    session.viewState.find.present()
    session.viewState.find.query = "password"
    return chatPreview(session)
}

#Preview("Find, Dark") {
    let session = ChatSession.preview(.finished)
    session.viewState.find.present()
    session.viewState.find.query = "login"
    return chatPreview(session)
        .preferredColorScheme(.dark)
}

#Preview("Find, Narrow, Not Found") {
    let session = ChatSession.preview(.finished)
    session.viewState.find.present()
    session.viewState.find.query = "logout"
    return chatPreview(session, width: 480)
}

#Preview("Awaiting Permission") {
    chatPreview(.preview(.awaitingPermission))
}

#Preview("Awaiting Permission, Dark") {
    chatPreview(.preview(.awaitingPermission))
        .preferredColorScheme(.dark)
}

#Preview("Awaiting Permission, Narrow") {
    chatPreview(.preview(.awaitingPermission), width: 480)
}

#Preview("Plan Approval") {
    chatPreview(ChatPreviewScenes.planApproval)
}

#Preview("Command Permission, Narrow") {
    chatPreview(ChatPreviewScenes.commandPermission, width: 480)
}

#Preview("Patch Permission, Several Files") {
    chatPreview(ChatPreviewScenes.patchPermission, width: 700)
}

#Preview("Patch Permission, Several Files, Dark") {
    chatPreview(ChatPreviewScenes.patchPermission, width: 700)
        .preferredColorScheme(.dark)
}

// About what is left of the smallest window under its toolbar and tab bar.
#Preview("Patch Permission, Short") {
    chatPreview(ChatPreviewScenes.patchPermission, width: 600, height: 320)
}

#Preview("Background Work") {
    chatPreview(ChatPreviewScenes.backgroundWork)
}

#Preview("Tool Calls Expanded") {
    ChatTranscriptView(
        session: .preview(.finished), actions: ChatViewActions(),
        expanded: ["fold:message-1", "message-1", "tool:sample-read", "tool:sample-search", "tool:sample-edit", "tool:sample-test"]
    )
    .background(Color(nsColor: .textBackgroundColor))
    .frame(width: previewSize.width, height: previewSize.height)
}

#Preview("Plan") {
    VStack(alignment: .leading, spacing: 12) {
        PlanView(plans: [ChatPlan(id: "plan", content: .entries(ChatPreviewSamples.plan))], activeID: "plan", state: PlanPresentation(isExpanded: true))
        PlanView(plans: [ChatPlan(id: "plan", content: .entries(ChatPreviewSamples.plan))], activeID: "plan", state: PlanPresentation())
    }
    .padding(20)
    .frame(width: 520, alignment: .leading)
    .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Compacting") {
    chatPreview(.preview(.compacting))
}

#Preview("Compacting, Dark") {
    chatPreview(.preview(.compacting))
        .preferredColorScheme(.dark)
}

#Preview("Compaction Summary Open") {
    ChatTranscriptView(session: .preview(.compacting), actions: ChatViewActions(), expanded: ["compaction:sample-compaction-1"])
        .background(Color(nsColor: .textBackgroundColor))
        .frame(width: previewSize.width, height: previewSize.height)
}

#Preview("Stopped at the Limit") {
    chatPreview(.preview(.stoppedAtLimit))
}

#Preview("Stopped at the Limit, Dark") {
    chatPreview(.preview(.stoppedAtLimit))
        .preferredColorScheme(.dark)
}

#Preview("Turn End Notes") {
    VStack(alignment: .leading, spacing: 0) {
        TurnEndNote(reason: .maxTokens, continueTurn: {})
        TurnEndNote(reason: .maxTurnRequests, continueTurn: {})
        TurnEndNote(reason: .maxTokens, continueTurn: nil)
        TurnEndNote(reason: .refusal, continueTurn: nil)
        TurnEndNote(reason: .unknown("context_exhausted"), continueTurn: nil)
    }
    .environment(\.chatAgentName, "Claude Code")
    .padding(20)
    .frame(width: 420, alignment: .leading)
    .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Agent Notices") {
    chatPreview(.preview(.agentNotices))
}

#Preview("Agent Notices, Dark") {
    chatPreview(.preview(.agentNotices))
        .preferredColorScheme(.dark)
}

#Preview("Info Notice") {
    chatPreview(.preview(.infoNotice))
}

#Preview("Warning Notice, Dark") {
    chatPreview(.preview(.warningNotice))
        .preferredColorScheme(.dark)
}

#Preview("Several Plans") {
    chatPreview(.preview(.severalPlans))
}

#Preview("Several Plans, Dark") {
    chatPreview(.preview(.severalPlans))
        .preferredColorScheme(.dark)
}

#Preview("Asking a Question") {
    chatPreview(.preview(.askingQuestion))
}

#Preview("Asking a Question, Dark") {
    chatPreview(.preview(.askingQuestion))
        .preferredColorScheme(.dark)
}

#Preview("Asking Several Questions") {
    chatPreview(.preview(.askingSeveralQuestions))
}

#Preview("Asking Several Questions, Dark") {
    chatPreview(.preview(.askingSeveralQuestions))
        .preferredColorScheme(.dark)
}

#Preview("Asking Several Questions, Short") {
    chatPreview(.preview(.askingSeveralQuestions), width: 600, height: 320)
}

#Preview("Asking a Form, Short") {
    chatPreview(.preview(.askingForm), width: 600, height: 320)
}

#Preview("Asking a Form") {
    chatPreview(.preview(.askingForm))
}

#Preview("Asking a Form, Dark") {
    chatPreview(.preview(.askingForm))
        .preferredColorScheme(.dark)
}

#Preview("Asking to Open a Page") {
    chatPreview(.preview(.askingURL))
}

#Preview("Waiting on a Page, Dark") {
    chatPreview(.preview(.awaitingURL))
        .preferredColorScheme(.dark)
}

#Preview("Question and Permission Queued") {
    chatPreview(ChatPreviewScenes.questionAfterPermission)
}

#Preview("Question While Signing In") {
    chatPreview(ChatPreviewScenes.questionWhileStarting)
}

#Preview("Question While Signing In, Dark") {
    chatPreview(ChatPreviewScenes.questionWhileStarting)
        .preferredColorScheme(.dark)
}

#Preview("Command Hint") {
    chatPreview(ChatPreviewScenes.commandHint)
}

#Preview("Command Hint, Dark") {
    chatPreview(ChatPreviewScenes.commandHint)
        .preferredColorScheme(.dark)
}

#Preview("Tool Call Image") {
    ChatTranscriptView(session: ChatPreviewScenes.toolImage, actions: ChatViewActions(), expanded: ["tool:sample-screenshot"])
        .background(Color(nsColor: .textBackgroundColor))
        .frame(width: previewSize.width, height: 500)
}

#Preview("Tool Call Image, Dark") {
    ChatTranscriptView(session: ChatPreviewScenes.toolImage, actions: ChatViewActions(), expanded: ["tool:sample-screenshot"])
        .background(Color(nsColor: .textBackgroundColor))
        .frame(width: previewSize.width, height: 500)
        .preferredColorScheme(.dark)
}

#Preview("Queued") {
    let session = ChatSession.preview(.streaming)
    session.queuedPrompts = [
        QueuedPrompt(text: "Then run the tests and fix whatever fails"),
        QueuedPrompt(text: "Also update the changelog, and mention that the old flag keeps working for one more release"),
    ]
    return chatPreview(session, width: 560)
}

#Preview("Suggested") {
    chatPreview(.preview(.suggested))
}

#Preview("Suggested, Dark") {
    chatPreview(.preview(.suggested))
        .preferredColorScheme(.dark)
}

#Preview("Suggested, Narrow") {
    chatPreview(.preview(.suggested), width: 420)
}

#Preview("Installing") {
    chatPreview(.preview(.installing))
}

#Preview("Sign In Required") {
    chatPreview(.preview(.signInRequired))
}

#Preview("Node Missing") {
    chatPreview(.preview(.nodeMissing))
}

#Preview("Can't Start") {
    chatPreview(ChatPreviewScenes.couldNotStart)
}

#Preview("Can't Restore") {
    chatPreview(ChatPreviewScenes.couldNotRestore)
}

#Preview("Can't Restore, Narrow") {
    chatPreview(ChatPreviewScenes.couldNotRestore, width: 320)
}

#Preview("Earlier Messages Missing") {
    chatPreview(ChatPreviewScenes.missingHistory)
}

#Preview("Ended") {
    chatPreview(.preview(.ended))
}

#Preview("Ended, Dark") {
    chatPreview(.preview(.ended))
        .preferredColorScheme(.dark)
}

#Preview("Subagent Running") {
    chatPreview(.preview(.subagentRunning))
}

#Preview("Subagent Running, Expanded") {
    ChatTranscriptView(session: .preview(.subagentRunning), actions: ChatViewActions(), expanded: ["tool:subagent:child-1"])
        .background(Color(nsColor: .textBackgroundColor))
        .frame(width: previewSize.width, height: previewSize.height)
}

#Preview("Subagent Running, Expanded, Dark") {
    ChatTranscriptView(session: .preview(.subagentRunning), actions: ChatViewActions(), expanded: ["tool:subagent:child-1"])
        .background(Color(nsColor: .textBackgroundColor))
        .frame(width: previewSize.width, height: previewSize.height)
        .preferredColorScheme(.dark)
}

#Preview("Subagent Asking") {
    chatPreview(.preview(.subagentAsking))
}

#Preview("Subagent Asking, Dark") {
    chatPreview(.preview(.subagentAsking))
        .preferredColorScheme(.dark)
}

#Preview("Parallel Subagents") {
    chatPreview(.preview(.parallelSubagents))
}

#Preview("Parallel Subagents, Dark") {
    chatPreview(.preview(.parallelSubagents))
        .preferredColorScheme(.dark)
}

#Preview("Subagent Finished, Expanded") {
    ChatTranscriptView(session: .preview(.subagentFinished), actions: ChatViewActions(), expanded: ["tool:subagent:child-1"])
        .background(Color(nsColor: .textBackgroundColor))
        .frame(width: previewSize.width, height: previewSize.height)
}

#Preview("Subagent Finished, Expanded, Dark") {
    ChatTranscriptView(session: .preview(.subagentFinished), actions: ChatViewActions(), expanded: ["tool:subagent:child-1"])
        .background(Color(nsColor: .textBackgroundColor))
        .frame(width: previewSize.width, height: previewSize.height)
        .preferredColorScheme(.dark)
}

/// Types a reply out on a timer, to watch the transcript follow it and to see that streaming
/// text does not make the rows above it move.
private struct LiveStreamingPreview: View {
    @State private var session = ChatPreviewScenes.waitingForReply

    private static let reply = ChatPreviewSamples.reply + "\n\n" + (1...12).map {
        "\($0). Another line of the answer, long enough to wrap in a narrow pane and to push the transcript past the end of the pane."
    }.joined(separator: "\n")

    var body: some View {
        chatPreview(session)
            .task {
                var remaining = Substring(Self.reply)
                while !remaining.isEmpty {
                    try? await Task.sleep(for: .milliseconds(40))
                    guard !Task.isCancelled else { return }
                    let chunk = remaining.prefix(Int.random(in: 2...9))
                    remaining = remaining.dropFirst(chunk.count)
                    session.transcript.apply(.agentMessageChunk(ContentChunk(content: .text(String(chunk)), messageId: "live")))
                }
                session.transcript.endTurn(.endTurn)
                session.isTurnRunning = false
            }
    }
}

#Preview("Dock Glass Morph, Live") {
    DockGlassMorphPreview()
}

#Preview("Dock Glass Morph, Live, Dark") {
    DockGlassMorphPreview()
        .preferredColorScheme(.dark)
}

/// The dock with its glass morphing whatever the defaults say, and buttons to send a permission
/// or a question into it and take it away again, to judge the morph in the canvas.
private struct DockGlassMorphPreview: View {
    @State private var session = ChatSession.preview(.finished)

    var body: some View {
        chatPreview(session)
            .environment(\.chatDockGlassMorph, true)
            .overlay(alignment: .topTrailing) {
                HStack {
                    Button(session.permissionRequests.isEmpty ? "Ask Permission" : "Answer Permission") {
                        session.permissionRequests = session.permissionRequests.isEmpty ? [ChatPreviewSamples.editPermissionRequest] : []
                    }
                    Button(session.elicitations.isEmpty ? "Ask Question" : "Answer Question") {
                        session.elicitations = session.elicitations.isEmpty ? [ChatPreviewSamples.choiceQuestion] : []
                    }
                }
                .padding(12)
            }
    }
}

/// Situations beyond `ChatSession.preview(_:)` that only the views need to see.
@MainActor
private enum ChatPreviewScenes {
    /// The prompt is sent and nothing has come back yet.
    static var waitingForReply: ChatSession {
        var transcript = ChatTranscript()
        transcript.apply(SessionSetup(modes: ChatPreviewSamples.modes, configOptions: ChatPreviewSamples.configOptions))
        transcript.appendUserPrompt([.text(ChatPreviewSamples.userPrompt)])
        return ChatSession(previewAgentName: "Claude Code", phase: .ready, transcript: transcript, isTurnRunning: true)
    }

    /// The turn is over, and the agent went back to work when the build it left running ended.
    static var unpromptedReply: ChatSession {
        var transcript = ChatTranscript()
        transcript.apply(SessionSetup(modes: ChatPreviewSamples.modes, configOptions: ChatPreviewSamples.configOptions))
        transcript.appendUserPrompt([.text("Build the project in the background and fix what breaks.")])
        transcript.apply(.agentMessageChunk(ContentChunk(content: .text("The build is running. I'll look at the result when it is done."))))
        transcript.endTurn(.endTurn)
        transcript.apply(.agentMessageChunk(ContentChunk(content: .text("The build failed in `LoginViewModel.swift`. Fixing it now."))))
        transcript.apply(.toolCall(ToolCall(toolCallId: "sample-fix", title: "Edit LoginViewModel.swift", kind: .edit, status: .inProgress)))
        let session = ChatSession(previewAgentName: "Claude Code", phase: .ready, transcript: transcript)
        session.isReplyingUnprompted = true
        return session
    }

    /// A turn that is over while a dev server and a subagent it started are still running.
    static var backgroundWork: ChatSession {
        var transcript = ChatTranscript()
        transcript.apply(SessionSetup(modes: ChatPreviewSamples.modes, configOptions: ChatPreviewSamples.configOptions))
        transcript.appendUserPrompt([.text("Start the dev server and have someone look into the flaky login test.")])
        var server = ToolCall(
            toolCallId: "sample-server", title: "npm run dev", kind: .execute, status: .completed,
            terminalOutput: "Command running in background with ID: b1."
        )
        server.toolName = "Bash"
        server.backgroundTaskId = "b1"
        var subagent = ToolCall(toolCallId: "sample-subagent", title: "Investigate the flaky login test", kind: .think, status: .completed)
        subagent.toolName = "Agent"
        subagent.startedBackgroundSubagent = true
        var search = ToolCall(toolCallId: "sample-step-1", title: "Search for \"testLogin\"", kind: .search, status: .completed)
        search.parentToolCallId = subagent.toolCallId
        var read = ToolCall(
            toolCallId: "sample-step-2", title: "Read Tests/LoginTests.swift", kind: .read, status: .inProgress,
            locations: [ToolCallLocation(path: "/Users/me/Projects/Acme/Tests/LoginTests.swift")]
        )
        read.parentToolCallId = subagent.toolCallId
        transcript.apply(.toolCall(server))
        transcript.apply(.toolCall(subagent))
        transcript.apply(.agentMessageChunk(ContentChunk(content: .text("The dev server is up, and a subagent is looking into the test."), messageId: "sample-started")))
        transcript.apply(.toolCall(search))
        transcript.apply(.toolCall(read))
        return ChatSession(previewAgentName: "Claude Code", phase: .ready, transcript: transcript)
    }

    /// Claude asking to leave plan mode, with wordy options and two more requests queued.
    static var planApproval: ChatSession {
        let call = ToolCall(
            toolCallId: "sample-plan", title: "Ready to code?", kind: .switchMode, status: .pending,
            content: [.content(.text("""
            ## Plan

            1. Tighten `isFormValid` so an empty password is rejected.
            2. Add `testEmptyPasswordIsInvalid`.
            3. Run the login tests.

            No public API changes.
            """))]
        )
        let request = ChatPermissionRequest(
            id: .int(1),
            options: [
                PermissionOption(optionId: "a", name: "Yes, and auto-accept edits", kind: .allowAlways),
                PermissionOption(optionId: "b", name: "Yes, and manually approve edits", kind: .allowOnce),
                PermissionOption(optionId: "c", name: "No, keep planning", kind: .rejectOnce),
            ],
            toolCall: call, requestedToolCall: ToolCallUpdate(toolCallId: call.toolCallId)
        )
        return ChatSession(
            previewAgentName: "Claude Code", phase: .ready, transcript: ChatPreviewSamples.pendingEditConversation,
            permissionRequests: [request, ChatPreviewSamples.editPermissionRequest], isTurnRunning: true
        )
    }

    /// Codex asking to run a command, with its sentence-long option names.
    static var commandPermission: ChatSession {
        let call = ToolCall(
            toolCallId: "sample-command", title: "Run command", kind: .execute, status: .pending,
            rawInput: ["command": ["bash", "-lc", "rm -rf build && swift build -c release --product archipel-hook"]]
        )
        let request = ChatPermissionRequest(
            id: .int(1),
            options: [
                PermissionOption(optionId: "allow_once", name: "Yes", kind: .allowOnce),
                PermissionOption(optionId: "allow_for_session", name: "Yes, and don't ask again for this command", kind: .allowAlways),
                PermissionOption(optionId: "cancel", name: "No, and tell Codex what to do differently", kind: .rejectOnce),
            ],
            toolCall: call, requestedToolCall: ToolCallUpdate(toolCallId: call.toolCallId)
        )
        return ChatSession(
            previewAgentName: "Codex", phase: .ready, transcript: ChatPreviewSamples.pendingEditConversation,
            permissionRequests: [request], isTurnRunning: true
        )
    }

    /// Codex asking to apply a patch: three hunks in one file, then two more files.
    static var patchPermission: ChatSession {
        func hunk(_ name: String, _ old: String, _ new: String) -> ToolCallContent {
            let body = (1...8).map { "    step(\($0))" }.joined(separator: "\n")
            return .diff(path: "/Users/me/Projects/Acme/Sources/Login/\(name).swift", oldText: "\(old)\n\(body)", newText: "\(new)\n\(body)")
        }
        let call = ToolCall(
            toolCallId: "sample-patch", title: "Edit files", kind: .edit, status: .pending,
            content: [
                hunk("LoginViewModel", "func validate() {", "func validate() throws {"),
                hunk("LoginViewModel", "func signIn() {", "func signIn() async throws {"),
                hunk("LoginViewModel", "func signOut() {", "func signOut() async {"),
                hunk("LoginView", "func submit() {", "func submit() async {"),
                hunk("PasswordField", "func clear() {", "func clear(animated: Bool) {"),
            ]
        )
        let request = ChatPermissionRequest(
            id: .int(1), options: ChatPreviewSamples.permissionOptions,
            toolCall: call, requestedToolCall: ToolCallUpdate(toolCallId: call.toolCallId)
        )
        return ChatSession(
            previewAgentName: "Codex", phase: .ready, transcript: ChatPreviewSamples.pendingEditConversation,
            permissionRequests: [request], isTurnRunning: true
        )
    }

    /// A permission request first, then a question behind it: one card, counted "1 of 2".
    static var questionAfterPermission: ChatSession {
        var question = ChatPreviewSamples.choiceQuestion
        question.arrival = 2
        var permission = ChatPreviewSamples.editPermissionRequest
        permission.arrival = 1
        return ChatSession(
            previewAgentName: "Claude Code", phase: .ready, transcript: ChatPreviewSamples.pendingEditConversation,
            permissionRequests: [permission], elicitations: [question], isTurnRunning: true
        )
    }

    /// The agent asking for a sign-in page while the chat is still starting.
    static var questionWhileStarting: ChatSession {
        ChatSession(previewAgentName: "Claude Code", phase: .starting(.signingIn), elicitations: [ChatPreviewSamples.linkQuestion])
    }

    /// A slash command just chosen from the list, waiting for its argument.
    static var commandHint: ChatSession {
        ChatSession(previewAgentName: "Claude Code", phase: .ready, transcript: ChatPreviewSamples.finishedConversation, draft: "/review ")
    }

    /// A screenshot the agent took, with a call named only by its tool.
    static var toolImage: ChatSession {
        var transcript = ChatTranscript()
        transcript.appendUserPrompt([.text("Take a screenshot of the login screen in the simulator.")])
        var screenshot = ToolCall(
            toolCallId: "sample-screenshot", title: "", kind: .other, status: .completed,
            content: [.content(.image(data: sampleImage, mimeType: "image/png", uri: "file:///tmp/login-screen.png"))]
        )
        screenshot.toolName = "mcp__simulator__screenshot"
        transcript.apply(.toolCall(screenshot))
        transcript.apply(.agentMessageChunk(ContentChunk(content: .text("Here is the login screen as it looks now."), messageId: "sample-image-reply")))
        transcript.endTurn(.endTurn)
        return ChatSession(previewAgentName: "Claude Code", phase: .ready, transcript: transcript)
    }

    /// A drawn stand-in for a screenshot, as base64 PNG.
    private static var sampleImage: String {
        let size = NSSize(width: 640, height: 400)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.systemBlue.withAlphaComponent(0.25).setFill()
            rect.fill()
            NSColor.white.setFill()
            rect.insetBy(dx: 160, dy: 90).fill()
            NSColor.systemBlue.setFill()
            NSRect(x: 220, y: 120, width: 200, height: 36).fill()
            return true
        }
        guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return "" }
        return png.base64EncodedString()
    }

    static var couldNotRestore: ChatSession {
        ChatSession(previewAgentName: "Claude Code", phase: .failed(.couldNotRestore(agentName: "Claude Code", error: "Internal error")))
    }

    static var missingHistory: ChatSession {
        let session = ChatSession(previewAgentName: "Claude Code", phase: .ready)
        session.isHistoryUnavailable = true
        return session
    }

    static var couldNotStart: ChatSession {
        let failure = ChatFailure(
            reason: .couldNotStart,
            title: "Can't Start Claude Code",
            message: "Claude Code quit while starting.",
            details: "Error: Cannot find module '/Users/me/.archipel/agents/claude/dist/index.js'\n    at Module._resolveFilename (node:internal/modules/cjs/loader:1145:15)"
        )
        return ChatSession(previewAgentName: "Claude Code", phase: .failed(failure))
    }
}
#endif
