import Foundation

/// Why something on another machine did not work. Text that comes from the machine or from ssh is
/// cut short and has its control characters removed before it gets in here.
public enum RemoteError: Error, Equatable, Sendable {
    /// The machine shows another key than the one this Mac knows. Either it was set up again or
    /// something is between it and this Mac. The user is not asked, and it is not retried.
    case hostKeyChanged(ChangedHostKey?)
    /// The user did not confirm the key of an unknown machine.
    case hostKeyNotAccepted
    case authenticationFailed(String)
    /// A question from ssh was dismissed or timed out.
    case questionUnanswered
    /// Reconnecting on its own ran into a question, such as a password. Only the user can go on.
    case needsAnswer
    case sshConfiguration(String)
    /// Helpers exist for Linux and macOS on arm64 and x86_64. Names what was found instead.
    case unsupportedSystem(String)
    /// This copy of the app does not contain the helper for that system.
    case helperMissing(String)
    case installFailed(String)
    case removalFailed(String)
    /// The helper is there but does not run.
    case helperFailed(String)
    case protocolMismatch(String)
    case brokenProtocol(String)

    case unreachable(String)
    case disconnected(String)
    case timedOut

    case notConnected
    /// The helper is from an older Archipel and can't do this. Connecting again replaces it.
    case helperOutdated
    /// This Mac has no port left for a page of the machine.
    case noFreePort
    /// The machine refused one request, with the helper's error code.
    case refused(code: String, message: String)
    case tooLarge
    case outputTooLarge(limit: Int)
    /// Too much input is waiting for a session that does not take it.
    case inputFull
    case sessionEnded
    /// Another Mac, or another entry for the same machine, still has sessions there.
    case usedByOthers(Int)

    /// Whether trying again later can help without anyone doing something first.
    public var isWorthRetrying: Bool {
        switch self {
        case .unreachable, .disconnected, .timedOut: true
        default: false
        }
    }
}

extension RemoteError: LocalizedError {
    public var errorDescription: String? {
        // Several of these end with what ssh or the machine said, which can be nothing.
        message.trimmingCharacters(in: .whitespaces)
    }

    private var message: String {
        switch self {
        case let .hostKeyChanged(key?): key.message
        case .hostKeyChanged(nil):
            String(localized: "The machine's key has changed. If you didn't reinstall it, someone may be intercepting the connection. Only remove the old key from known_hosts if you know why it changed.")
        case .hostKeyNotAccepted: String(localized: "The machine's key wasn't confirmed.")
        case let .authenticationFailed(detail): String(localized: "The machine didn't accept the sign-in. \(detail)")
        case .questionUnanswered: String(localized: "ssh asked a question that wasn't answered.")
        case .needsAnswer: String(localized: "ssh needs something from you to reconnect, such as a password or a touch on your security key.")
        case let .sshConfiguration(detail): String(localized: "ssh can't use its configuration. \(detail)")
        case let .unsupportedSystem(found): String(localized: "Archipel doesn't support this system: \(found). It works with Linux and macOS on arm64 and x86_64.")
        case let .helperMissing(platform): String(localized: "This copy of Archipel doesn't include its helper for \(platform).")
        case let .installFailed(detail): String(localized: "Archipel couldn't install its helper on the machine. \(detail)")
        case let .removalFailed(detail): String(localized: "Archipel couldn't remove its helper from the machine. \(detail)")
        case let .helperFailed(detail): String(localized: "Archipel's helper couldn't start on the machine. \(detail)")
        case let .protocolMismatch(version): String(localized: "The helper on the machine (\(version)) doesn't work with this version of Archipel.")
        case let .brokenProtocol(detail): String(localized: "The helper on the machine sent something unexpected: \(detail)")
        case let .unreachable(detail): String(localized: "The machine can't be reached. \(detail)")
        case let .disconnected(detail): String(localized: "The connection to the machine was lost. \(detail)")
        case .timedOut: String(localized: "The machine didn't answer in time.")
        case .notConnected: String(localized: "The machine isn't connected.")
        case .helperOutdated: String(localized: "The helper on the machine is from an older version of Archipel. Connect again to update it.")
        case .noFreePort: String(localized: "This Mac has no free port to show the page on.")
        case let .refused(code, message):
            switch (code, message) {
            case ("NoSuchSession", _), ("SessionDied", _): String(localized: "The session no longer exists on the machine.")
            case ("SessionBusy", _): String(localized: "A session on the machine isn't responding.")
            case ("SpawnTimeout", _): String(localized: "The program didn't start in time. Its folder may be on a disk that doesn't respond.")
            case ("SpawnFailed", _) where message.hasSuffix("NOENT"): String(localized: "The program or folder doesn't exist on the machine.")
            default: String(localized: "The machine reported an error: \(code) \(message)")
            }
        case .tooLarge: String(localized: "That is too large to send to the machine.")
        case let .outputTooLarge(limit): String(localized: "The command printed more than \(limit / 1_048_576) MB and was stopped.")
        case .inputFull: String(localized: "The session isn't taking any more input right now.")
        case .sessionEnded: String(localized: "The session has ended.")
        case .usedByOthers(1): String(localized: "Another Mac still has a session there.")
        case let .usedByOthers(count): String(localized: "Other Macs still have \(count) sessions there.")
        }
    }
}

extension String {
    /// For text from the far side that ends up in front of the user: one line, no control or
    /// invisible formatting characters, bounded.
    var plain: String {
        var result = String.UnicodeScalarView()
        for scalar in unicodeScalars.prefix(4000) {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: result.append(" ")
            default: result.append(scalar)
            }
        }
        return String(String(result).split(separator: " ").joined(separator: " ").prefix(500))
    }
}

extension RemoteError {
    /// The session is there and doesn't answer, because its process is stuck or suspended. The only
    /// refusal that doesn't settle anything.
    public var isBusySession: Bool { if case .refused(code: "SessionBusy", _) = self { true } else { false } }
}
