import ACPKit
import Foundation

/// What the chat asks of the app around it. The chat itself only knows its conversation: opening
/// tabs, settings and the terminal belong to whoever hosts it.
public struct ChatViewActions {
    /// Open a file the agent mentioned, at a 1-based line when it named one.
    public var openFile: @MainActor (URL, Int?) -> Void
    /// Open a link from a reply, following the app's own rules for where links go.
    public var openLink: @MainActor (URL) -> Void
    /// Run a terminal-type sign-in method of the agent in a terminal the host shows. Nil when the
    /// host has no terminal to offer, which hides those methods' buttons.
    public var signInInTerminal: (@MainActor (AuthMethod) -> Void)?
    public var openAgentSettings: @MainActor () -> Void
    /// Start the agent again after it ended. Nil when the host restarts agents itself, as an
    /// orchestrator run does for its workers, which hides the button.
    public var restart: (@MainActor () -> Void)?
    /// Start the agent again without the conversation it could not restore. The host does it, since
    /// it knows the tab by that conversation's id and title. Nil hides the button.
    public var startNewConversation: (@MainActor () -> Void)?
    /// Nil when the chat is not a tab of its own to close, which hides the button.
    public var close: (@MainActor () -> Void)?
    /// The user typed or clicked in the chat, which counts as having seen what it shows.
    public var userInteracted: @MainActor () -> Void
    /// Files were dropped on the chat, which also focuses its composer. The host gets no click for a drop,
    /// so it has to be told.
    public var tookDrop: @MainActor () -> Void
    /// The agent's earlier conversations in this worktree. Nil when the host has none to offer,
    /// as for an orchestrator run's chats, which hides every way to them.
    public var history: History?

    /// What the chat needs to show and act on the agent's earlier conversations. The host owns
    /// the list and decides where it comes from; the chat only asks.
    public struct History {
        public var model: ChatHistory
        /// Fetch the list unless the one held is still fresh. Cheap to call often.
        public var refresh: @MainActor (ChatHistory.Trigger) -> Void
        /// Fetch the next page, when the model says there is one.
        public var loadMore: @MainActor () -> Void
        /// Show the conversation: the tab that has it open, this chat when nothing would be lost,
        /// or a new tab.
        public var open: @MainActor (ChatHistory.Entry) -> Void
        public var delete: @MainActor (ChatHistory.Entry) -> Void
        public var undoDelete: @MainActor () -> Void

        /// Deleting and undoing default to the model's own, which asks the agent through its
        /// `performDelete`.
        public init(
            model: ChatHistory,
            refresh: @escaping @MainActor (ChatHistory.Trigger) -> Void,
            loadMore: @escaping @MainActor () -> Void,
            open: @escaping @MainActor (ChatHistory.Entry) -> Void,
            delete: (@MainActor (ChatHistory.Entry) -> Void)? = nil,
            undoDelete: (@MainActor () -> Void)? = nil
        ) {
            self.model = model
            self.refresh = refresh
            self.loadMore = loadMore
            self.open = open
            self.delete = delete ?? { model.delete($0.id) }
            self.undoDelete = undoDelete ?? { model.undoDelete() }
        }
    }

    public init(
        openFile: @escaping @MainActor (URL, Int?) -> Void = { _, _ in },
        openLink: @escaping @MainActor (URL) -> Void = { _ in },
        signInInTerminal: (@MainActor (AuthMethod) -> Void)? = nil,
        openAgentSettings: @escaping @MainActor () -> Void = {},
        restart: (@MainActor () -> Void)? = nil,
        startNewConversation: (@MainActor () -> Void)? = nil,
        close: (@MainActor () -> Void)? = nil,
        userInteracted: @escaping @MainActor () -> Void = {},
        tookDrop: @escaping @MainActor () -> Void = {},
        history: History? = nil
    ) {
        self.openFile = openFile
        self.openLink = openLink
        self.signInInTerminal = signInInTerminal
        self.openAgentSettings = openAgentSettings
        self.restart = restart
        self.startNewConversation = startNewConversation
        self.close = close
        self.userInteracted = userInteracted
        self.tookDrop = tookDrop
        self.history = history
    }
}
