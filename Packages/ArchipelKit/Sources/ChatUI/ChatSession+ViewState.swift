import Foundation
import Observation

/// State of the chat's views that has to outlive them. A tab that is switched away from loses
/// its views, and a turn's elapsed time or an open find bar must not start over when it returns.
///
/// The app opens and steps Find through the session's `canFind`, `showFind` and `stepFind`,
/// since the menu bar knows sessions, not views.
@MainActor @Observable
final class ChatViewState {
    /// Times the running turn for the status line.
    private(set) var turnClock = TurnClock()
    let find = ChatFindModel()
    /// The conversation history panel over the composer.
    let history = ChatHistoryPresentation()
    /// What the user has answered so far in the agent's open questions.
    let questions = QuestionDrafts()
    /// The last request to scroll the transcript to an item. Each request is new, so asking for
    /// the same item twice scrolls twice.
    private(set) var itemReveal: ItemReveal?

    /// Counts the prompts the composer sent straight away, rather than queued. Each brings the
    /// transcript back to its end; a prompt that leaves the queue on its own at a turn's end does
    /// not pull a reader who scrolled up.
    private(set) var composerSends = 0
    /// The plan pill above the composer. Kept here since the pill gives way to every permission
    /// or question card and comes back after it.
    let plan = PlanPresentation()

    /// Where the reader left the transcript. Not observed: the transcript view keeps its own copy
    /// while it is on screen and only starts from this one.
    @ObservationIgnored var reading = TranscriptReading()

    struct ItemReveal: Equatable {
        var itemID: String
        var number: Int
    }

    /// Scrolls the transcript to the row of the item `itemID`, opening what hides it.
    func reveal(itemID: String) {
        itemReveal = ItemReveal(itemID: itemID, number: (itemReveal?.number ?? 0) + 1)
    }

    func composerSent() {
        composerSends += 1
    }

    @ObservationIgnored private var isFollowing = false

    /// Keeps the clock in step with `session` from now on. The chat view calls this when it
    /// appears, and only the first call does anything.
    ///
    /// The clock starts with whatever is running at that moment. A view is on screen before its
    /// composer can send anything, so that is normally every turn from its start; only a prompt the
    /// app sends to a chat that was never shown is timed from when it first is.
    func follow(_ session: ChatSession) {
        guard !isFollowing else { return }
        isFollowing = true
        track(session)
    }

    private func track(_ session: ChatSession) {
        let (turn, isWaiting) = withObservationTracking {
            // Below zero, so a reply without a prompt is never taken for a turn.
            (session.isTurnRunning ? session.turnCount : session.isReplyingUnprompted ? -session.followUpCount : nil, session.isAwaitingUser)
        } onChange: { [weak self, weak session] in
            // Observation reports a change before it is made. Reading it comes a step later.
            Task { @MainActor in
                guard let self, let session else { return }
                self.track(session)
            }
        }
        var clock = turnClock
        clock.update(turn: turn, isWaitingOnUser: isWaiting, now: .now)
        if clock != turnClock { turnClock = clock }
    }

    /// Sets the clock by hand, for previews of a turn that has been running for a while.
    func setTurnClock(_ clock: TurnClock) {
        isFollowing = true
        turnClock = clock
    }
}

extension ChatSession {
    /// Whether there is a conversation on screen to search.
    public var canFind: Bool {
        guard !transcript.items.isEmpty else { return false }
        switch phase {
        case .ready, .ended: return true
        case .starting, .failed: return false
        }
    }

    /// Opens Find in the conversation, or moves the cursor back into its field. False when
    /// there is nothing to search.
    @discardableResult
    public func showFind() -> Bool {
        guard canFind else { return false }
        viewState.find.present()
        return true
    }

    /// Steps to the next hit, or with `forward` false to the one before. Opens Find first when
    /// it is closed. False when there is nothing to search.
    @discardableResult
    public func stepFind(forward: Bool) -> Bool {
        guard canFind else { return false }
        viewState.find.step(forward: forward)
        return true
    }

    /// Closes Find and gives the keyboard back to the composer.
    func dismissFind() {
        guard viewState.find.isPresented else { return }
        viewState.find.dismiss()
        requestComposerFocus()
    }
}
