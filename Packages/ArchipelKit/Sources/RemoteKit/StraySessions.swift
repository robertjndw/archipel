import Foundation

extension RemoteSession {
    /// The note of a terminal used to sign in to an agent. For a tab's terminal the note is the tab's id.
    public static let signInNote = "sign-in"

    /// Whether this is a terminal of ours that nothing on this Mac uses any more, so nobody would ever end
    /// it. `tabs` are all known sessions, open or not. When some may be missing it is nil, and the terminals
    /// of tabs are left alone. `signIns` are the sessions of the sign-ins in progress.
    public func isStrayTerminal(tabs: Set<UUID>?, signIns: Set<String>) -> Bool {
        guard isOurs, kind == .terminal else { return false }
        if note == Self.signInNote { return !signIns.contains(id) }
        guard let tabs, let tab = UUID(uuidString: note) else { return false }
        return !tabs.contains(tab)
    }
}
