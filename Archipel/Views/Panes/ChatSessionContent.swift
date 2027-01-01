import ACPKit
import ArchipelCore
import ChatUI
import EditorUI
import SwiftUI

/// A session shown as a chat. The chat only knows its conversation; this gives it the app around
/// it: tabs for files and links, Settings, a terminal for signing in, and the session's restart
/// and close.
///
/// Equatable on its inputs, and its body reads nothing from the model, only captures it: a
/// workspace change elsewhere leaves the chat, and the closures it is handed, alone.
struct ChatSessionContent: View, Equatable {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @Environment(\.openSettings) private var openSettings
    let chat: ChatSession
    let sessionID: Session.ID
    let tabID: ArchipelCore.Tab.ID
    /// Passed in rather than asked here, like everything the closures depend on.
    let hasTerminalEngine: Bool
    /// The agent's own mark, which lives in the app's asset catalog where the chat cannot load it.
    let agentSymbolName: String
    /// The agent's earlier conversations in this worktree, shared with the agent's other chat
    /// tabs there. Nil hides the history.
    var history: ChatHistory?
    /// Whether the chat is in the focused pane.
    var isFocused = true
    @AppStorage(LayoutDefaults.chatZoom) private var zoom = Double(ChatZoom.actualSize)

    nonisolated static func == (lhs: ChatSessionContent, rhs: ChatSessionContent) -> Bool {
        lhs.chat === rhs.chat && lhs.sessionID == rhs.sessionID && lhs.tabID == rhs.tabID
            && lhs.hasTerminalEngine == rhs.hasTerminalEngine && lhs.agentSymbolName == rhs.agentSymbolName
            && lhs.history === rhs.history && lhs.isFocused == rhs.isFocused
    }

    var body: some View {
        ChatView(session: chat, actions: actions, agentSymbol: Image(symbol: agentSymbolName), zoom: zoom, focusOnMount: isFocused)
    }

    private var actions: ChatViewActions {
        let model = model
        let window = window
        let sessionID = sessionID
        let tabID = tabID
        let openSettings = openSettings
        // Any chat can sign in this way, also one that could not switch to a terminal session:
        // the sign-in runs the chat's own agent, not the agent's terminal interface.
        var signInInTerminal: (@MainActor (AuthMethod) -> Void)?
        if hasTerminalEngine {
            signInInTerminal = { method in model.startTerminalSignIn(method, for: sessionID) }
        }
        return ChatViewActions(
            openFile: { url, line in
                if let line { EditorReveal.request(url, line: line, column: nil) }
                model.openFile(url, in: model.workspace.worktree(containing: sessionID)?.id, preview: false)
            },
            openLink: { model.openChatLink($0, from: sessionID) },
            signInInTerminal: signInInTerminal,
            openAgentSettings: {
                SettingsView.select(.agents)
                openSettings()
            },
            restart: { [weak window] in window?.restartSession(sessionID) },
            startNewConversation: { [weak window] in window?.restartSession(sessionID, fresh: true) },
            close: { [weak window] in window?.close(tab: tabID) },
            userInteracted: { model.acknowledge(sessionID) },
            tookDrop: { model.focusDropTarget(showing: sessionID) },
            history: history.map { model.historyActions(for: $0, sessionID: sessionID) }
        )
    }
}

// The UI test build has no sample chats, see `AppModel.chatPreview`.
#if DEBUG && !UITESTS
#Preview("Finished") {
    ChatSessionContent(chat: .preview(.finished), sessionID: PreviewFixtures.claudeSessionID, tabID: UUID(), hasTerminalEngine: true, agentSymbolName: "claude.logo")
        .previewEnvironment(AppModel.chatPreview())
        .frame(width: 700, height: 500)
}

#Preview("Awaiting Permission, Dark") {
    ChatSessionContent(chat: .preview(.awaitingPermission), sessionID: PreviewFixtures.claudeSessionID, tabID: UUID(), hasTerminalEngine: true, agentSymbolName: "claude.logo")
        .previewEnvironment(AppModel.chatPreview(.awaitingPermission))
        .frame(width: 700, height: 500)
        .preferredColorScheme(.dark)
}

#Preview("Sign In Required") {
    ChatSessionContent(chat: .preview(.signInRequired), sessionID: PreviewFixtures.claudeSessionID, tabID: UUID(), hasTerminalEngine: true, agentSymbolName: "claude.logo")
        .previewEnvironment(AppModel.chatPreview(.signInRequired))
        .frame(width: 700, height: 500)
}

#Preview("Installing") {
    ChatSessionContent(chat: .preview(.installing), sessionID: PreviewFixtures.claudeSessionID, tabID: UUID(), hasTerminalEngine: true, agentSymbolName: "claude.logo")
        .previewEnvironment(AppModel.chatPreview(.installing))
        .frame(width: 700, height: 500)
}
#endif
