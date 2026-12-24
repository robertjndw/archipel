import Foundation

/// Why Claude on this Mac was not started for a remote project. There is no weaker way to start it.
public enum RemoteClaudeError: Error, Equatable, Sendable, LocalizedError {
    case claudeMissing(String)
    /// Installed as a script that another program runs, which would have to be let into the sandbox.
    case claudeNotNative(String)
    case claudeTooOld(found: String, needed: String)
    /// This version does not know options that the isolation is made of.
    case optionsMissing([String])
    case sandboxUnavailable
    /// The try with a throwaway home did not end the way it has to. For the log and the curious.
    case trialFailed(String)
    /// Claude offered itself more than the tools for the machine, or read a file here.
    case notIsolated(String)
    case invalidSessionID(String)
    case filesNotWritten(String)

    public var errorDescription: String? {
        switch self {
        case let .claudeMissing(path): String(localized: "Claude Code can't be found at \(path).")
        case .claudeNotNative: String(localized: "Claude can only run on this Mac for a remote project when it is installed with its own installer or with Homebrew.")
        case let .claudeTooOld(found, needed): String(localized: "Claude Code \(found) is too old to run on this Mac for a remote project. Update it to \(needed) or later.")
        case let .optionsMissing(options): String(localized: "This version of Claude Code can't be kept to the remote machine. It doesn't know \(options.joined(separator: ", ")).")
        case .sandboxUnavailable: String(localized: "Claude can't be kept to the remote machine, because the sandbox for that isn't available on this Mac.")
        case let .trialFailed(detail): String(localized: "Archipel couldn't check that Claude keeps to the remote machine, so it wasn't started. \(detail)")
        case let .notIsolated(detail): String(localized: "This version of Claude Code doesn't keep to the remote machine, so it wasn't started. \(detail)")
        case .invalidSessionID: String(localized: "This conversation can't be opened, because its id isn't valid.")
        case let .filesNotWritten(reason): String(localized: "Claude couldn't be started, because its files couldn't be written. \(reason)")
        }
    }
}
