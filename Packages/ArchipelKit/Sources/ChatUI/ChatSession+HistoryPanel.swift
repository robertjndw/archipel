import Foundation
import Observation

/// Whether the conversation history panel is open over the composer. Kept with the session like
/// Find, since the menu bar and the command palette know sessions, not views.
@MainActor @Observable
final class ChatHistoryPresentation {
    private(set) var isPresented = false
    /// Counts requests to put the cursor in the panel's search field. Asking while the panel is
    /// open already moves the cursor back into it, as Command-F does for Find.
    private(set) var focusRequests = 0

    @ObservationIgnored private var answeredFocusRequests = 0

    func present() {
        isPresented = true
        focusRequests += 1
    }

    func dismiss() {
        isPresented = false
    }

    /// True once for each request, so the field takes the keyboard once rather than on every
    /// update.
    func takeFocusRequest() -> Bool {
        guard answeredFocusRequests != focusRequests else { return false }
        answeredFocusRequests = focusRequests
        return true
    }
}

extension ChatSession {
    /// Whether the panel could open: the conversation and its composer are on screen. Whether the
    /// agent lists conversations at all is the host's to know.
    public var canShowHistory: Bool {
        phase.isReady
    }

    /// Opens the conversation history over the composer, or puts the cursor back into its
    /// search field. False when the composer is not on screen. The panel only shows for a chat
    /// whose host passed `ChatViewActions.history`.
    @discardableResult
    public func showHistory() -> Bool {
        guard canShowHistory else { return false }
        viewState.history.present()
        return true
    }

    /// Whether the agent lists its conversations, as far as this chat can tell. Previews, which
    /// never connect, say yes so the history can be looked at.
    var offersHistory: Bool {
        configuration == nil || canListSessions
    }

    /// Whether the history panel is open.
    public var isShowingHistory: Bool {
        viewState.history.isPresented
    }

    /// Closes the panel and gives the keyboard back to the composer.
    func dismissHistory() {
        guard viewState.history.isPresented else { return }
        viewState.history.dismiss()
        requestComposerFocus()
    }
}
