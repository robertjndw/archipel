import ArchipelCore
import Foundation

/// How a boundary is worded wherever it is chosen or shown, so the island editor, the project
/// settings, the sidebar and the tabs say the same thing.
extension Boundary {
    var title: String {
        switch self {
        case .fullAccess: String(localized: "Full Access", comment: "Boundary choice: agents may change files anywhere the user can")
        case .worktreeOnly: String(localized: "This Worktree Only", comment: "Boundary choice: agents may change files only in their own worktree")
        }
    }

    /// The tooltip and VoiceOver label of the lock that marks bounded worktrees and sessions.
    static var boundedDescription: String {
        String(localized: "Can only change files in its worktree", comment: "Tooltip and accessibility label of the lock on a bounded project or session")
    }

    /// The boundary is read when a session launches, so a change never reaches one already running.
    static var appliesFromNowOn: String {
        String(localized: "This applies to sessions started from now on. Running sessions keep their access until they restart.")
    }
}
