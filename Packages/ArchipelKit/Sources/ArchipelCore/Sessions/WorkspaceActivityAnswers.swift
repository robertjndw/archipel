import Foundation

/// The token behind the activity's Allow and Deny buttons. A button press carries the token of the
/// state it was drawn from, and only the token minted for the request now on top may answer: the
/// activity can lag behind the sessions by an update, and a press must never answer a request the
/// user did not read.
public struct WorkspaceActivityAnswers: Sendable {
    /// What a token stands for.
    public struct Subject: Equatable, Sendable {
        public var sessionID: UUID
        public var request: SessionActivity.PendingRequest?
        /// The session's status, as the app keys it for notifications.
        public var status: String

        public init(sessionID: UUID, request: SessionActivity.PendingRequest?, status: String) {
            self.sessionID = sessionID
            self.request = request
            self.status = status
        }
    }

    private var current: (subject: Subject, token: String)?

    public init() {}

    /// The same token for as long as the subject stays the same, so an unchanged request does not
    /// make the activity update; a new one for anything else. Nil clears it.
    public mutating func token(for subject: Subject?, mint: () -> String = { UUID().uuidString }) -> String? {
        guard let subject else {
            current = nil
            return nil
        }
        if let current, current.subject == subject { return current.token }
        let token = mint()
        current = (subject, token)
        return token
    }

    /// Nil for a token that is not the current one, or not for this session.
    public func subject(answeredBy sessionID: UUID, token: String) -> Subject? {
        guard let current, current.token == token, current.subject.sessionID == sessionID else { return nil }
        return current.subject
    }

    /// A token answers once. A second press, before the activity has caught up, would otherwise
    /// type into whatever the agent shows next.
    public mutating func spend(_ token: String) {
        if current?.token == token { current = nil }
    }
}
