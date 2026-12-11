import ArchipelCore
import SwiftUI

/// The items about a session itself, shared by its tab's context menu and its sidebar row's, so a
/// session offers the same actions under the same names wherever it is right-clicked.
enum SessionMenuEntries {
    /// `show` brings the session on screen, for the items that act on what is shown there.
    static func entries(
        model: AppModel, session: Session, renaming: Binding<RenameTarget?>, show: @escaping () -> Void
    ) -> [SidebarMenuEntry] {
        let id = session.id
        var entries: [SidebarMenuEntry] = [
            .button(SidebarMenuButton(title: String(localized: "Rename Session…"), symbol: "pencil") {
                renaming.wrappedValue = RenameTarget(kind: .session(id), name: session.displayTitle)
            }),
            .button(SidebarMenuButton(title: String(localized: "Restart Session"), symbol: "arrow.clockwise") {
                model.restartSession(id)
            }),
        ]
        if session.agentSessionID != nil {
            entries.append(.button(SidebarMenuButton(title: String(localized: "Restart with a New Conversation"), symbol: "plus.bubble") {
                model.restartSession(id, fresh: true)
            }))
        }
        if model.isHistoryAgent(session.agent.adapter) {
            entries.append(.button(SidebarMenuButton(title: String(localized: "History…"), symbol: "clock.arrow.circlepath") {
                // History lists the selected worktree's, which showing the session makes this one's.
                show()
                model.showHistory()
            }))
        }
        if model.canSwitchInterface(id) {
            let target = session.effectiveInterface.other
            // The words of the Session menu and the command palette. "Open in" is for what leaves
            // the tab where it is and shows it somewhere else.
            entries.append(.button(SidebarMenuButton(title: String(localized: "Switch to \(target.title)"), symbol: target.symbolName) {
                model.requestInterfaceSwitch(target, for: id)
            }))
        }
        return entries
    }
}
