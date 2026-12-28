import AppKit
import ArchipelCore
import EditorUI

// Structural changes (closing and moving tabs, removing a worktree whose folder stays, renames) go on
// the key window's undo manager, which is what Edit > Undo reaches when focus is on a terminal, the
// sidebar or a tab bar. The file editor answers `undoManager` with its buffer's own, so while it has
// focus ⌘Z keeps undoing typing and never reaches these. Every action holds ids and value snapshots,
// so one recorded for something that has since gone away finds nothing and beeps.
extension AppModel {
    private var windowUndoManager: UndoManager? {
        // The key window's, since that is where ⌘Z goes: closing a tab from a context menu in a
        // background window leaves the keyboard where it was.
        (window(for: NSApp.keyWindow) ?? activeWindow).nsWindow?.undoManager
    }

    /// Run from inside an undo, this lands on the redo stack, which is how each action below
    /// registers its own inverse.
    private func registerUndo(_ actionName: String, _ handler: @escaping (AppModel) -> Void) {
        guard let undo = windowUndoManager else { return }
        undo.registerUndo(withTarget: self, handler: handler)
        undo.setActionName(actionName)
    }

    // MARK: Tabs

    func registerReopen(_ closed: ClosedTab) {
        registerUndo(String(localized: "Close Tab")) { $0.reopen(closed) }
    }

    private func reopen(_ closed: ClosedTab) {
        var reopened: Tab.ID?
        changingSelection(keyboard: .wentToTab) { reopened = $0.reopen(closed) }
        guard let reopened else { return NSSound.beep() }
        if let session = closed.session { handOverUnsentPrompts(of: [session]) }
        // Through the normal close, so redoing it still asks about unsaved edits or a busy agent.
        registerUndo(String(localized: "Close Tab")) { $0.activeWindow.close(tab: reopened) }
    }

    /// Call after bringing the sessions back. One that stayed away because another tab has its
    /// conversation by now leaves that tab what it never sent.
    func handOverUnsentPrompts(of sessions: [Session]) {
        for session in sessions where workspace.session(id: session.id) == nil {
            guard let conversation = session.agentSessionID,
                  let holder = workspace.session(agent: session.agent, agentSessionID: conversation)?.id else { continue }
            unsentPrompts.move(from: session.id, to: holder)
            if let chat = chats[holder] { unsentPrompts.give(to: chat, of: holder) }
        }
    }

    /// `before` is where the tab was before a move or split. A drop that left it where it was
    /// records nothing.
    func registerMove(of id: Tab.ID, from before: TabPlacement?, actionName: String) {
        guard let before, let after = workspace.placement(ofTab: id), before != after else { return }
        registerUndo(actionName) { $0.place(tab: id, at: before, actionName: actionName) }
    }

    private func place(tab id: Tab.ID, at placement: TabPlacement, actionName: String) {
        let current = workspace.placement(ofTab: id)
        var placed = false
        changingSelection { placed = $0.place(tab: id, at: placement) }
        guard placed, let current else { return NSSound.beep() }
        registerUndo(actionName) { $0.place(tab: id, at: current, actionName: actionName) }
    }

    // MARK: Worktrees

    /// Only for a worktree whose folder stayed on disk and whose git record was left alone. Anything
    /// git removed cannot be brought back by putting the row back.
    /// `comments` are the worktree's review comments as they were when it went. The status poll
    /// forgets them once the worktree is gone, so the undo carries its own copy.
    func registerRestore(_ removed: RemovedWorktree, comments: [ReviewComment] = []) {
        registerUndo(String(localized: "Remove Worktree")) { $0.restore(removed, comments: comments) }
    }

    private func restore(_ removed: RemovedWorktree, comments: [ReviewComment]) {
        var restored = false
        changingSelection { restored = $0.restore(removed) }
        guard restored else { return NSSound.beep() }
        handOverUnsentPrompts(of: removed.worktree.sessions)
        // Adding a comment that is still there replaces it, so this is safe before the poll ran too.
        for comment in comments { reviewComments.add(comment, in: removed.worktree.path) }
        refreshBranches()
        refreshWorktreeDiscovery()
        registerUndo(String(localized: "Remove Worktree")) { $0.removeKeepingFolder(removed.worktree.id) }
    }

    private func removeKeepingFolder(_ id: Worktree.ID) {
        guard let removal = workspace.removal(ofWorktree: id) else { return NSSound.beep() }
        let comments = reviewComments.comments(in: removal.worktree.path)
        changingSelection { $0.removeWorktree(id: id, dismiss: true) }
        missingWorktrees.remove(id)
        refreshWorktreeDiscovery()
        registerRestore(removal, comments: comments)
    }

    // MARK: Archive

    /// One undo for a whole batch. Restoring runs git and can fail, so there is no redo: archiving
    /// again goes through the menu, which asks when it has to.
    func registerArchiveUndo(of ids: [Worktree.ID]) {
        registerUndo(Self.archiveUndoName(for: .worktrees(ids))) { model in
            // Restored or deleted from the archive list since.
            let archived = ids.filter { model.workspace.archivedWorktree(id: $0) != nil }
            guard !archived.isEmpty else { return NSSound.beep() }
            model.restoreArchivedWorktrees(archived)
        }
    }

    private static func archiveUndoName(for target: ArchiveNotice.Target) -> String {
        switch target {
        case .worktrees(let ids) where ids.count > 1: String(localized: "Archive Worktrees")
        case .worktrees: String(localized: "Archive Worktree")
        case .island: String(localized: "Archive Island")
        }
    }

    /// The notice's Undo. Through the undo manager while the archive is the last thing on it, so
    /// Edit > Undo does not offer it a second time. Something done since keeps its own undo.
    func undoArchive(_ notice: ArchiveNotice) {
        guard notice.phase == .archived else { return }
        if let undo = windowUndoManager, undo.canUndo, undo.undoActionName == Self.archiveUndoName(for: notice.target) {
            return undo.undo()
        }
        switch notice.target {
        case .worktrees(let ids): restoreArchivedWorktrees(ids)
        case .island(let id): restoreArchivedIsland(id)
        }
    }

    func registerArchiveUndo(ofIsland id: Island.ID) {
        registerUndo(Self.archiveUndoName(for: .island(id))) { $0.restoreArchivedIslandForUndo(id) }
    }

    private func restoreArchivedIslandForUndo(_ id: Island.ID) {
        guard restoreArchivedIsland(id) else { return }
        // Through the request, so redoing it still asks while an agent is at work.
        registerUndo(String(localized: "Archive Island")) { model in
            guard let island = model.workspace.island(id: id), model.canArchive(island) else { return NSSound.beep() }
            model.requestArchive(of: island)
        }
    }

    // MARK: Renames

    func setTitle(ofSession id: Session.ID, to title: String, custom: Bool) {
        guard let old = workspace.session(id: id), old.title != title || old.hasCustomTitle != custom else { return }
        mutate {
            $0.updateSession(id: id) {
                $0.title = title
                $0.hasCustomTitle = custom
            }
        }
        registerUndo(String(localized: "Rename Session")) { $0.setTitle(ofSession: id, to: old.title, custom: old.hasCustomTitle) }
    }

    func renameProject(_ id: Project.ID, to name: String) {
        guard let old = workspace.project(id: id)?.name, old != name else { return }
        mutate { $0.renameProject(id: id, to: name) }
        registerUndo(String(localized: "Rename Project")) { $0.renameProject(id, to: old) }
    }

    func updateIsland(_ id: Island.ID, name: String, symbol: String, tint: Tint, boundary: Boundary) {
        guard let old = workspace.island(id: id),
              (old.name, old.symbol, old.tint, old.boundary) != (name, symbol, tint, boundary)
        else { return }
        mutate {
            $0.updateIsland(id: id) { island in
                island.name = name
                island.symbol = symbol
                island.tint = tint
                island.boundary = boundary
            }
        }
        let actionName = (old.symbol, old.tint, old.boundary) == (symbol, tint, boundary) ? String(localized: "Rename Island") : String(localized: "Edit Island")
        registerUndo(actionName) { $0.updateIsland(id, name: old.name, symbol: old.symbol, tint: old.tint, boundary: old.boundary) }
    }
}
