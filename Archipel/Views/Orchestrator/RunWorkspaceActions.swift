import AppKit
import ArchipelCore
import ChatUI
import EditorUI
import GitKit
import InspectorUI

/// What a run's views open in the rest of the window: the Changes inspector, a file an agent
/// touched, a link from a reply. The run's chats are not sessions of the workspace, so the app's
/// session-based routes do not know where they belong; these go by the run's worktree instead.
@MainActor
enum RunWorkspaceActions {
    /// Opens the inspector on Changes by writing the tab to the defaults it reads, as
    /// `AppActions.revealInspector` does. Does nothing without a window, as in a preview.
    static func showChanges(in window: WindowModel?) {
        guard let window else { return }
        window.showsInspector = true
        UserDefaults.standard.set(InspectorView.Tab.changes.rawValue, forKey: InspectorView.selectedTabKey)
    }

    /// The working-tree diff of a file the run changed, or the file itself when git sees no change
    /// in it, as after a task that was committed.
    static func openTouchedFile(_ path: String, model: AppModel, worktreeID: Worktree.ID, root: URL) {
        let relative = relativePath(path, in: root)
        let status = model.gitState(for: worktreeID)?.status
        if status?.unstaged.contains(where: { $0.path == relative }) == true {
            model.openDiff(path: relative, staged: false, preview: true)
        } else if status?.staged.contains(where: { $0.path == relative }) == true {
            model.openDiff(path: relative, staged: true, preview: true)
        } else {
            model.openFile(root.appending(path: relative), in: worktreeID, preview: true)
        }
    }

    /// Agents mostly name files relative to the worktree, but some write them out in full.
    static func relativePath(_ path: String, in root: URL) -> String {
        let base = root.path(percentEncoded: false)
        let prefix = base.hasSuffix("/") ? base : base + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    /// A link clicked in one of the run's chats, sent where links from a session's chat go.
    static func openLink(_ url: URL, model: AppModel, worktreeID: Worktree.ID) {
        let alternate = NSEvent.modifierFlags.contains(.option)
        switch ChatLinkPolicy.destination(for: url) {
        case .web(let url):
            model.openWebLink(url, alternate: alternate, in: worktreeID)
        case .mail(let url):
            NSWorkspace.shared.open(url)
        case .file(let url, let position):
            if model.isDirectory(url) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
                return
            }
            if let position { EditorReveal.request(url, line: position.line, column: position.column) }
            model.openFile(url, in: worktreeID, preview: true)
        case .reveal(let url):
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case nil:
            break
        }
    }
}
