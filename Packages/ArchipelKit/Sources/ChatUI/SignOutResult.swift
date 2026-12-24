/// How asking an agent to sign out ended, as the account row in Settings reports it.
public enum SignOutResult: Sendable, Equatable {
    case signedOut
    /// Nothing to tell the user: they left, or the app gave up for them.
    case cancelled
    /// A full sentence for the user.
    case failed(String)

    /// The agent did not answer within the app's patience.
    public static func timedOut(agentName: String) -> SignOutResult {
        .failed(String(localized: "Couldn't sign out. \(agentName) didn't respond."))
    }
}

extension ChatAgentServiceError {
    /// What this error means for a sign-out through `ChatAgentService`. `machineName` is where the
    /// agent runs, nil for this Mac.
    public func signOutResult(agentName: String, on machineName: String? = nil) -> SignOutResult {
        switch self {
        // The agent refused to start without a sign-in, which is the state signing out leads to.
        case .signInRequired: .signedOut
        case .cancelled: .cancelled
        case .unsupported: .failed(String(localized: "\(agentName) doesn't support signing out from Archipel."))
        // Only a chat installs the adapter, and an agent never started as a chat holds no sign-in
        // of Archipel's.
        case .notInstalled where machineName != nil:
            .failed(String(localized: "Nothing to sign out of yet: \(agentName) hasn't been used as a chat on \(machineName ?? "")."))
        case .notInstalled: .failed(String(localized: "Nothing to sign out of yet: \(agentName) hasn't been used as a chat on this Mac."))
        case let .couldNotStart(failure): .failed(String(localized: "Couldn't sign out. \(failure.message)"))
        case let .failed(message): .failed(String(localized: "Couldn't sign out. \(message)"))
        }
    }
}
