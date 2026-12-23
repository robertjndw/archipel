import AppKit
import ArchipelCore
import ChatUI
import EditorUI
import GitKit
import InspectorUI
import RemoteFolderKit

/// What a run's views open in the rest of the window: the Changes inspector, a file an agent
/// touched, a link from a reply. The run's chats are not sessions of the workspace, so the app's
/// session-based routes do not know where they belong; these go by the run's worktree instead.
@MainActor
enum RunWorkspaceActions {
    /// Does nothing without a window, as in a preview.
    static func showChanges(in window: WindowModel?) {
        window?.revealInspector(.changes)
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
            guard let url = file(path, in: root) else { return }
            model.openFile(url, in: worktreeID, preview: true)
        }
    }

    /// For a worktree on another machine `path` is that machine's, and so is the file.
    static func relativePath(_ path: String, in root: URL) -> String {
        ChatFolder(root.path(percentEncoded: false)).relativePath(ofAgentPath: path)
    }

    /// Nil for a path that says nothing on the worktree's machine.
    static func file(_ path: String, in root: URL) -> URL? {
        guard root.isRemote else { return root.appending(path: relativePath(path, in: root)) }
        return ChatFolder(root.path(percentEncoded: false)).url(ofAgentPath: path)
    }

    /// A link clicked in one of the run's chats, sent where links from a session's chat go.
    static func openLink(_ url: URL, model: AppModel, worktreeID: Worktree.ID) {
        if let root = model.workspace.worktree(id: worktreeID)?.path, root.isRemote,
           let file = ChatLinkPolicy.remoteFile(for: url, in: ChatFolder(root.path(percentEncoded: false))) {
            if let position = file.position { EditorReveal.request(file.url, line: position.line, column: position.column) }
            return model.openFile(file.url, in: worktreeID, preview: true)
        }
        if url.isFileURL, !model.canReachFiles(ofWorktree: worktreeID) { return }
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
