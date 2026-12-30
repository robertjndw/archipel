import Foundation

extension SessionStatus {
    /// How a session's state is worded wherever it is spelled out: tooltips, the peek, notifications.
    public var label: String {
        switch self {
        case .notStarted: String(localized: "Not running")
        case .starting: String(localized: "Starting")
        case .working: String(localized: "Working")
        case .needsAttention(.permission): String(localized: "Needs your approval")
        case .needsAttention: String(localized: "Waiting for you")
        case .finished: String(localized: "Finished")
        case .exited(let code): code == 0 ? String(localized: "Ended") : String(localized: "Exited with code \(code)")
        }
    }
}

extension SessionActivity {
    /// Like `status.label`, but a finished turn can also have failed or still have work running, and a
    /// session on a machine that is away only has what it was last seen doing.
    public var label: String {
        if isLastKnown {
            return needsUser ? String(localized: "Last seen waiting for you") : String(localized: "Last seen working")
        }
        guard status == .finished else { return status.label }
        if failedTurn, !showsProgress { return String(localized: "Stopped by an error") }
        return showsProgress ? SessionStatus.working.label : status.label
    }

    /// What the status glyph says, in words: its tooltip, and what VoiceOver reads wherever a session
    /// is listed. Nil where there is no glyph, for a session that never ran or sits at its first prompt.
    public var statusDescription: String? {
        if isLastKnown { return label }
        switch status {
        case .notStarted:
            return nil
        case .finished where !failedTurn && !showsProgress:
            if unread { return String(localized: "Finished, unread") }
            return completedTurn ? label : nil
        default:
            return label
        }
    }
}
