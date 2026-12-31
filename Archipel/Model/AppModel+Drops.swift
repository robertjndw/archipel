import ArchipelCore
import ChatUI
import Foundation
import TerminalKit

/// Files and text dropped onto a session go into its terminal as a paste, or into its chat's
/// composer: files as attachments, text into the draft.
extension AppModel {
    /// Tabs are dragged as their bare id string, which looks like any other
    /// text to a drop target. Such a string landing in a shell would be noise
    /// at best, so drops of ids the workspace knows are turned away.
    func isInternalDragPayload(_ text: String) -> Bool {
        guard let id = UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return workspace.tab(id: id) != nil
            || workspace.session(id: id) != nil
            || workspace.worktree(id: id) != nil
            || workspace.project(id: id) != nil
            || workspace.island(id: id) != nil
    }

    /// The session behind a tab if it has a terminal that can still take input, or a chat that has
    /// not ended. A chat still starting keeps what it is given for its first prompt.
    func dropTargetSession(of tab: ArchipelCore.Tab) -> Session.ID? {
        guard case .session(let id) = tab.content else { return nil }
        if let chat = chat(of: id) {
            if case .ended = chat.phase { return nil }
            return id
        }
        guard let terminal = terminal(of: id), !terminal.hasExited else { return nil }
        return id
    }

    /// Brings the tab forward first so the paste happens where the user is looking.
    func pasteFiles(_ urls: [URL], intoSessionOf tab: Tab.ID) {
        guard !urls.isEmpty, let session = showDropTarget(of: tab) else { return }
        if let chat = chat(of: session) {
            chat.addAttachments(urls)
        } else {
            terminal(of: session)?.pasteFileURLs(urls)
        }
    }

    func pasteText(_ text: String, intoSessionOf tab: Tab.ID) {
        guard !text.isEmpty, !isInternalDragPayload(text), let session = showDropTarget(of: tab) else { return }
        if let chat = chat(of: session) {
            // So the dropped text does not run into the last word typed.
            let separator = chat.draft.isEmpty || chat.draft.last?.isWhitespace == true ? "" : " "
            chat.draft += separator + text
        } else {
            terminal(of: session)?.paste(text)
        }
    }

    /// For a drop on the terminal or chat itself, which takes the keyboard. Without this, ⌘W and Split
    /// Right would still act on the pane that had the focus before. `id` is the session's, or the run's
    /// for a chat of an orchestrator run.
    func focusDropTarget(showing id: UUID) {
        if let tab = workspace.tab(showing: id) ?? workspace.tab(showingRun: id) { focusDropTarget(tab.id) }
    }

    private func showDropTarget(of tabID: Tab.ID) -> Session.ID? {
        guard let tab = workspace.tab(id: tabID), let session = dropTargetSession(of: tab) else { return nil }
        focusDropTarget(tabID)
        return session
    }

    private func focusDropTarget(_ tabID: Tab.ID) {
        // The window the tab is in, which a drop from another app does not make key.
        let worktree = workspace.worktree(containingTab: tabID)
        let window = worktree.flatMap { workspace.window(holding: $0.id) }.flatMap { self.window(id: $0.id) } ?? activeWindow
        setActiveWindow(window.id)
        window.select(tab: tabID)
        if let pane = worktree?.panes.first(where: { $0.tabs.contains { $0.id == tabID } }) {
            window.focus(pane: pane.id)
        }
        window.focusFocusedTab()
    }
}
