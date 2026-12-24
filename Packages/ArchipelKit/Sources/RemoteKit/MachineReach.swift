/// What to tell someone who wants to use a machine. Its phase alone would have them read an error for
/// half a second, then "connecting", then the error again, for as long as the tries go on.
public enum MachineReach: Equatable, Sendable {
    case connected
    /// On the way there, or lost a moment ago and probably right back.
    case connecting
    /// Not reached. It goes on trying by itself, and stays like this while it does.
    case retrying(RemoteError)
    /// Only the user can go on. Nil when nothing went wrong.
    case disconnected(RemoteError?)

    /// Why there is no connection.
    public var error: RemoteError? {
        switch self {
        case .connected, .connecting: nil
        case let .retrying(error): error
        case let .disconnected(error): error
        }
    }

    /// What led to a phase, as far as it matters to the user.
    struct History: Equatable {
        /// The last one since the machine was connected or someone started to connect.
        private(set) var failure: RemoteError?
        /// The connection was there until a moment ago.
        private(set) var isRecentlyLost = false

        mutating func follow(_ phase: RemoteMachine.Phase) {
            switch phase {
            case .connected:
                failure = nil
                isRecentlyLost = true
            case let .waiting(_, error): failure = error
            case .idle, .failed: self = History()
            case .connecting, .installing: break
            }
        }

        /// The connection has been gone for too long to be called lost a moment ago.
        mutating func runOutOfPatience() { isRecentlyLost = false }

        /// The user wants to connect. They get to see that it is tried, and then how that went.
        mutating func startOver() { self = History() }
    }

    init(_ phase: RemoteMachine.Phase, after history: History) {
        switch phase {
        case .connected: self = .connected
        case .idle: self = .disconnected(nil)
        case let .failed(error): self = .disconnected(error)
        case let .waiting(_, error): self = history.isRecentlyLost ? .connecting : .retrying(error)
        case .connecting, .installing:
            self = history.isRecentlyLost ? .connecting : history.failure.map(Self.retrying) ?? .connecting
        }
    }

    /// For a phase that nothing led to.
    public init(_ phase: RemoteMachine.Phase) { self.init(phase, after: History()) }
}
