extension ChatSession {
    /// Shows a short message from the app hosting the chat, in the same place as the chat's own
    /// notices, such as a sign-in terminal that could not be started. Replaces any notice shown.
    public func showHostNotice(_ text: String) {
        notice = text
    }
}
