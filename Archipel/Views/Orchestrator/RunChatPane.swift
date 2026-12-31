import AgentKit
import ArchipelCore
import ChatUI
import EditorUI
import SwiftUI
import UISupport

/// One of the run's agent sessions as a chat: the planner's conversation, a task's attempt or a
/// review. Finding the chat is here; showing it is `RunChatPane`.
struct RunChatSlot: View {
    /// The row it belongs to. Two tasks follow one another in the same slot.
    let item: RunItemID
    let runtime: ChatRunRuntime
    /// Nil before the run has started the session.
    let sessionID: UUID?
    let session: RunAgentSession?
    let worktreeID: Worktree.ID
    let runID: UUID
    /// A stopped run starts nothing more, so a session it never got to is not "starting".
    var isRunActive = true
    /// What is being waited for when there is no session yet, such as "Starting the planner".
    let startingMessage: String
    let isFocused: Bool

    var body: some View {
        let chat = sessionID.flatMap { runtime.chat(for: $0) }
        let isStarting = chat == nil && session?.endedAt == nil && isRunActive
        ZStack {
            conversation(chat)
            // Over the chat, which arrives under it at once: only the message fades. By row, or one
            // that is starting would fade out over the conversation of the next.
            ZStack {
                if isStarting {
                    VStack(spacing: 10) {
                        OrbitIndicator()
                            .controlSize(.small)
                        Text(startingMessage)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityElement(children: .combine)
                    .transition(.handOver)
                }
            }
            .allowsHitTesting(isStarting)
            .id(item)
        }
    }

    @ViewBuilder
    private func conversation(_ chat: ChatSession?) -> some View {
        if let chat {
            RunChatPane(
                chat: chat,
                role: session?.role ?? .worker,
                agentSymbolName: session?.agent.adapter.symbolName ?? "sparkles",
                worktreeID: worktreeID,
                runID: runID,
                isFocused: isFocused
            )
            .equatable()
            // One worker's scroll position and folds must not carry over to the next. The chat keeps
            // its own for when it comes back.
            .id(ObjectIdentifier(chat))
        } else if let session, session.endedAt != nil {
            // A session that never reported ready ended before there was a conversation to keep.
            RunQuietMessage(
                session.isReady ? String(localized: "The conversation isn't kept after a relaunch.") : String(localized: "This session ended before it started."),
                systemImage: "text.bubble"
            )
        } else if !isRunActive {
            RunQuietMessage(String(localized: "This part of the run never started."), systemImage: "text.bubble")
        }
    }
}

/// Equatable on its inputs, and its body reads nothing from the model, only captures it, the way
/// `ChatSessionContent` does: a streaming worker redraws its chat and nothing around it, and a
/// change to the run elsewhere leaves the chat alone.
struct RunChatPane: View, Equatable {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    let chat: ChatSession
    let role: RunRole
    let agentSymbolName: String
    let worktreeID: Worktree.ID
    let runID: UUID
    /// Whether the run is in the focused pane.
    var isFocused = true
    @AppStorage(LayoutDefaults.chatZoom) private var zoom = Double(ChatZoom.actualSize)

    nonisolated static func == (lhs: RunChatPane, rhs: RunChatPane) -> Bool {
        lhs.chat === rhs.chat && lhs.role == rhs.role && lhs.agentSymbolName == rhs.agentSymbolName
            && lhs.worktreeID == rhs.worktreeID && lhs.runID == rhs.runID && lhs.isFocused == rhs.isFocused
    }

    var body: some View {
        ChatView(
            session: chat,
            actions: actions,
            agentSymbol: Image(symbol: agentSymbolName),
            zoom: zoom,
            presentation: OrchestratorTab.presentation(for: role),
            focusOnMount: isFocused
        )
    }

    /// No restart and no close: the run starts its agents again itself, and the chat is not a
    /// tab of its own. Leaving both nil hides their buttons.
    private var actions: ChatViewActions {
        let model = model
        let worktreeID = worktreeID
        let runID = runID
        let openSettings = openSettings
        return ChatViewActions(
            openFile: { url, line in
                if let line { EditorReveal.request(url, line: line, column: nil) }
                model.openFile(url, in: worktreeID, preview: false)
            },
            openLink: { RunWorkspaceActions.openLink($0, model: model, worktreeID: worktreeID) },
            signInInTerminal: nil,
            openAgentSettings: {
                SettingsView.select(.agents)
                openSettings()
            },
            restart: nil,
            close: nil,
            userInteracted: { model.acknowledge(runID) },
            tookDrop: { model.focusDropTarget(showing: runID) }
        )
    }
}

/// A line in place of content that is not there, quieter than `ContentUnavailableView`: the
/// missing thing is ordinary, not a problem.
struct RunQuietMessage: View {
    let message: String
    let systemImage: String

    init(_ message: String, systemImage: String) {
        self.message = message
        self.systemImage = systemImage
    }

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.title2)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tertiary)
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

// The UI test build has no sample chats, see `AppModel.chatPreview`.
#if DEBUG && !UITESTS
#Preview("Chat") {
    RunChatPane(chat: .preview(.finished), role: .worker, agentSymbolName: "claude.logo", worktreeID: PreviewFixtures.mainWorktreeID, runID: OrchestratorPreviews.runID)
        .environment(AppModel.preview())
        .frame(width: 640, height: 480)
}

#Preview("Chat Gone, Dark") {
    RunQuietMessage("The conversation isn't kept after a relaunch.", systemImage: "text.bubble")
        .frame(width: 480, height: 300)
        .background(Color(nsColor: .textBackgroundColor))
        .preferredColorScheme(.dark)
}
#endif
