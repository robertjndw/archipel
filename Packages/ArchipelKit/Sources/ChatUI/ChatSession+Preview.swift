#if DEBUG
import ACPKit
import Foundation

extension ChatSession {
    /// The situations a chat view has to handle, for `preview(_:agentName:)`.
    public enum PreviewState: Sendable, CaseIterable {
        /// Ready, nothing said yet.
        case empty
        /// A finished turn with every kind of content.
        case finished
        /// Mid-turn: streaming text and a running tool call.
        case streaming
        /// Waiting on a permission request for an edit.
        case awaitingPermission
        /// Downloading the chat adapter.
        case installing
        /// Signed out, with one sign-in method of each kind.
        case signInRequired
        /// Node.js is missing.
        case nodeMissing
        /// The agent crashed after a finished turn.
        case ended
        /// Mid-turn, the agent compacting the conversation, with an earlier compaction done.
        case compacting
        /// A turn that stopped at the output limit, which can be continued.
        case stoppedAtLimit
        /// A finished turn with a notice from the agent of each severity, the error on top.
        case agentNotices
        /// A finished turn with a notice from the agent that is only information.
        case infoNotice
        /// A finished turn with a warning from the agent.
        case warningNotice
        /// Mid-turn, with a checklist plan, a Markdown plan and a plan not started yet.
        case severalPlans
        /// Claude asking one thing with a few answers to choose from.
        case askingQuestion
        /// Claude asking three things at once, one page each.
        case askingSeveralQuestions
        /// A form with one field of each kind.
        case askingForm
        /// A page to open in the browser.
        case askingURL
        /// A page the user opened, which the agent has not said is done.
        case awaitingURL
        /// A finished turn, with the agent's guess at the next prompt in the empty composer.
        case suggested
        /// Mid-turn, one subagent at work on its eighth step.
        case subagentRunning
        /// Mid-turn, a subagent asking to run a command, its card saying which one asks.
        case subagentAsking
        /// Mid-turn, five subagents at once: three at work, one asking, one done.
        case parallelSubagents
        /// A finished turn built on a subagent's answer.
        case subagentFinished
    }

    /// A session showing `state`, with sample content and no process.
    public static func preview(_ state: PreviewState, agentName: String = "Claude Code") -> ChatSession {
        let session = previewSession(state, agentName: agentName)
        // Typing an @ in a live preview offers the sample project's files.
        session.fileIndex = WorktreeFileIndex(root: URL(filePath: "/Users/me/Projects/Acme", directoryHint: .isDirectory), files: previewFiles)
        return session
    }

    /// The sample project the preview conversations are about.
    static let previewFiles = [
        ".github/workflows/ci.yml",
        ".gitignore",
        "Package.swift",
        "README.md",
        "Sources/App/AcmeApp.swift",
        "Sources/Login/LoginView.swift",
        "Sources/Login/LoginViewModel.swift",
        "Sources/Login/PasswordField.swift",
        "Sources/Networking/Session.swift",
        "Sources/Networking/SessionStore.swift",
        "Tests/LoginTests/LoginViewModelTests.swift",
        "Tests/NetworkingTests/SessionStoreTests.swift",
    ]

    private static func previewSession(_ state: PreviewState, agentName: String) -> ChatSession {
        let info = Implementation(name: "claude-agent-acp", title: agentName, version: "0.110.0")
        switch state {
        case .empty:
            var transcript = ChatTranscript()
            transcript.apply(SessionSetup(modes: ChatPreviewSamples.modes, configOptions: ChatPreviewSamples.configOptions))
            return ChatSession(previewAgentName: agentName, phase: .ready, transcript: transcript, agentInfo: info)
        case .finished:
            return ChatSession(previewAgentName: agentName, phase: .ready, transcript: ChatPreviewSamples.finishedConversation, agentInfo: info)
        case .streaming:
            return ChatSession(
                previewAgentName: agentName, phase: .ready, transcript: ChatPreviewSamples.streamingConversation,
                isTurnRunning: true, agentInfo: info
            )
        case .awaitingPermission:
            return ChatSession(
                previewAgentName: agentName, phase: .ready, transcript: ChatPreviewSamples.pendingEditConversation,
                permissionRequests: [ChatPreviewSamples.editPermissionRequest], isTurnRunning: true, agentInfo: info
            )
        case .installing:
            return ChatSession(previewAgentName: agentName, phase: .starting(.installing(agentName: agentName, fraction: 0.42)))
        case .signInRequired:
            // One of each kind so both buttons show; real agents offer one kind or the other.
            let failure = ChatFailure(
                reason: .signInRequired(
                    agentMethods: [AuthMethod(id: "api-key", name: "Use an API Key", type: .agent)],
                    terminalMethods: [AuthMethod(id: "claude-ai-login", name: "Claude Account", type: .terminal, args: ["--cli", "auth", "login"])]
                ),
                title: "Sign In to \(agentName)",
                message: "\(agentName) needs you to sign in before it can answer."
            )
            var transcript = ChatTranscript()
            transcript.appendUserPrompt([.text(ChatPreviewSamples.userPrompt)])
            transcript.endTurn(nil)
            return ChatSession(previewAgentName: agentName, phase: .failed(failure), transcript: transcript, agentInfo: info)
        case .nodeMissing:
            let failure = ChatFailure(
                reason: .nodeMissing,
                title: "Node.js Is Required",
                message: "\(agentName) needs Node.js to run as a chat. Install it from nodejs.org or with Homebrew, then try again."
            )
            return ChatSession(previewAgentName: agentName, phase: .failed(failure))
        case .ended:
            let ending = ChatEnding(
                exitCode: 1, isClean: false,
                message: "\(agentName) quit unexpectedly (exit code 1).",
                details: "Error: ENOENT: no such file or directory, open '/Users/me/.claude/settings.json'\n    at Object.openSync (node:fs:573:18)"
            )
            return ChatSession(previewAgentName: agentName, phase: .ended(ending), transcript: ChatPreviewSamples.finishedConversation, agentInfo: info)
        case .compacting:
            return ChatSession(
                previewAgentName: agentName, phase: .ready, transcript: ChatPreviewSamples.compactingConversation,
                isTurnRunning: true, agentInfo: info
            )
        case .stoppedAtLimit:
            return ChatSession(previewAgentName: agentName, phase: .ready, transcript: ChatPreviewSamples.stoppedConversation, agentInfo: info)
        case .agentNotices, .infoNotice, .warningNotice:
            let session = ChatSession(previewAgentName: agentName, phase: .ready, transcript: ChatPreviewSamples.finishedConversation, agentInfo: info)
            let notices = ChatPreviewSamples.agentNotices
            session.agentNotices = switch state {
            case .infoNotice: [notices[0]]
            case .warningNotice: [notices[1]]
            default: notices
            }
            return session
        case .severalPlans:
            return ChatSession(
                previewAgentName: agentName, phase: .ready, transcript: ChatPreviewSamples.severalPlansConversation,
                isTurnRunning: true, agentInfo: info
            )
        case .askingQuestion, .askingSeveralQuestions, .askingForm, .askingURL, .awaitingURL:
            var question = switch state {
            case .askingSeveralQuestions: ChatPreviewSamples.severalQuestions
            case .askingForm: ChatPreviewSamples.formQuestion
            case .askingURL, .awaitingURL: ChatPreviewSamples.linkQuestion
            default: ChatPreviewSamples.choiceQuestion
            }
            question.isAwaitingCompletion = state == .awaitingURL
            return ChatSession(
                previewAgentName: agentName, phase: .ready, transcript: ChatPreviewSamples.askingConversation(question),
                elicitations: [question], isTurnRunning: true, agentInfo: info
            )
        case .suggested:
            var transcript = ChatPreviewSamples.finishedConversation
            transcript.apply(.unknown(kind: "prompt_suggestions_update", raw: [
                "sessionUpdate": "prompt_suggestions_update",
                "suggestions": [
                    ["prompt": [["type": "text", "text": "Add a test for an empty password, then run the whole login suite"]]],
                    ["prompt": [["type": "text", "text": "Commit the fix"]]],
                ],
            ]))
            return ChatSession(previewAgentName: agentName, phase: .ready, transcript: transcript, agentInfo: info)
        case .subagentRunning:
            return ChatSession(
                previewAgentName: agentName, phase: .ready, transcript: ChatPreviewSamples.runningSubagentConversation,
                isTurnRunning: true, agentInfo: info
            )
        case .subagentAsking, .parallelSubagents:
            let asking = state == .subagentAsking
            return ChatSession(
                previewAgentName: agentName, phase: .ready,
                transcript: asking ? ChatPreviewSamples.askingSubagentConversation : ChatPreviewSamples.parallelSubagentsConversation,
                permissionRequests: [ChatPreviewSamples.subagentPermissionRequest(from: asking ? "child-1" : "child-4")],
                isTurnRunning: true, agentInfo: info
            )
        case .subagentFinished:
            return ChatSession(previewAgentName: agentName, phase: .ready, transcript: ChatPreviewSamples.finishedSubagentConversation, agentInfo: info)
        }
    }
}
#endif
