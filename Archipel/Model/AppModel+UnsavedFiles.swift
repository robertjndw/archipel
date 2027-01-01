import ArchipelCore
import EditorUI
import Foundation

/// Edits that were never saved because the app crashed or the Mac lost power, see `FileRecovery`.
extension AppModel {
    /// Brings them back as unsaved edits. Most of their tabs were restored with the workspace. A file
    /// without one gets a new tab, or its edits could be neither saved nor discarded.
    ///
    /// When the workspace is a stand-in for one that could not be read, or has no worktree to put a tab
    /// in, the copies stay on disk for a later start.
    func reopenUnsavedFiles() {
        guard canSave else { return }
        let hasOpenWorktree = activeWindow.openWorktree != nil
        for url in documents.restoreUnsaved(where: { hasOpenWorktree || worktree(holding: $0) != nil }) {
            let tabs = workspace.allWorktrees.lazy.flatMap(\.panes).flatMap(\.tabs)
            if let tab = tabs.first(where: { tab in
                guard case .file(let shown) = tab.content else { return false }
                return documents.sharesBuffer(shown, url)
            }) {
                pin(tab: tab.id)
            } else {
                // Not selected, so the user stays in the worktree that was open.
                open(.file(url), in: worktree(holding: url)?.id, preview: false, select: false)
            }
        }
    }

    /// The innermost one, since a worktree can lie inside another.
    private func worktree(holding file: URL) -> Worktree? {
        let path = file.path(percentEncoded: false)
        return workspace.allWorktrees
            .filter { $0.path.machineID == file.machineID && path.hasPrefix(Project.worktreeKey($0.path) + "/") }
            .max { $0.path.pathComponents.count < $1.path.pathComponents.count }
    }
}
