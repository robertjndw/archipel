import Foundation

/// What to do when the user tries a session on another machine again.
public enum RemoteRetry: Equatable, Sendable {
    /// Only the attempt to show it failed. Its program may be in the middle of its work, so it is
    /// looked for and shown, and never ended.
    case showAgain
    /// End the program, if there is one, and start another.
    case startAnew

    /// - Parameters:
    ///   - hasProgram: One was started and is not known to be gone.
    ///   - failed: The pane says why the session can't be shown, in place of its terminal.
    ///   - fresh: The user asked for a new conversation.
    public init(hasProgram: Bool, failed: Bool, fresh: Bool) {
        self = hasProgram && failed && !fresh ? .showAgain : .startAnew
    }
}

extension Dictionary where Key == UUID, Value == SessionActivity {
    /// Whether something is at work that stops when this Mac sleeps. What `goesOnWithoutThisMac` is
    /// true for doesn't count, however busy: its last known status can be days old by now.
    public func needThisMacAwake(except goesOnWithoutThisMac: (UUID) -> Bool) -> Bool {
        contains { $1.isBusy && !goesOnWithoutThisMac($0) }
    }
}
