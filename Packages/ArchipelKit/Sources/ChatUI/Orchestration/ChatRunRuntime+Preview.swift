#if DEBUG
import Foundation

extension ChatRunRuntime {
    /// Shows `chat` as the conversation of `session`, as if the run had started it. The chat has
    /// no process; sending to it does nothing.
    public func showPreviewChat(_ chat: ChatSession, for session: UUID) {
        chats[session] = chat
    }
}
#endif
