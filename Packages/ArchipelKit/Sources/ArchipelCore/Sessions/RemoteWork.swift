import Foundation

/// What to do when the user tries a session on another machine again.
public enum RemoteRetry: Equatable, Sendable {
    /// The session just isn't shown. Its program may be in the middle of its work, so it is looked for
    /// and shown, and never ended.
    case showAgain
    /// End the program, if there is one, and start another.
    case startAnew

    /// - Parameters:
    ///   - hasProgram: One was started and is not known to be gone.
    ///   - failed: The pane says why the session can't be shown, in place of its terminal: an
    ///     attempt failed, its machine was removed, or Remote Machines is off.
    ///   - fresh: The user asked for a new conversation.
    public init(hasProgram: Bool, failed: Bool, fresh: Bool) {
        self = hasProgram && failed && !fresh ? .showAgain : .startAnew
    }
}

/// What is known here of how a shell on another machine is used. Its processes can't be looked at, so this
/// errs on the side of asking before it is ended.
public struct RemoteShellUse: Equatable, Sendable {
    /// It was started by an earlier run of the app, or by another Mac.
    public var isResumed = false
    /// The user pressed Return in it.
    public var hasInput = false

    public init() {}

    public var mayRunCommand: Bool { isResumed || hasInput }
}

extension Dictionary where Key == UUID, Value == SessionActivity {
    /// Whether something is at work that stops when this Mac sleeps. What `goesOnWithoutThisMac` is
    /// true for doesn't count, however busy: its last known status can be days old by now.
    public func needThisMacAwake(except goesOnWithoutThisMac: (UUID) -> Bool) -> Bool {
        contains { $1.isBusy && !goesOnWithoutThisMac($0) }
    }
}
