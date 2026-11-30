#if DEBUG
import ArchipelCore
import Foundation

extension ChatRunRuntime {
    /// A runtime that starts nothing, for previews: every session it is asked for fails to start.
    public static func preview() -> ChatRunRuntime {
        ChatRunRuntime(makeChat: { _, _, _ in nil })
    }

    /// Shows `chat` as the conversation of `session`, as if the run had started it. The chat has
    /// no process; sending to it does nothing.
    public func showPreviewChat(_ chat: ChatSession, for session: UUID) {
        chats[session] = chat
    }
}
#endif
