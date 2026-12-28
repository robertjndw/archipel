import Foundation
import RemoteFolderKit

public enum CloneLocation {
    /// The folder to suggest as the parent of a new clone into `island`.
    ///
    /// Only compares paths and never touches the disk, so tests can pass any folders they like.
    public static func suggestedParent(
        for island: Island,
        in workspace: Workspace,
        worktreesRoot: URL,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let explicit = island.cloneDirectory, !explicit.isRemote { return directory(explicit) }

        let homePath = home.standardizedFileURL.path
        let rootPath = worktreesRoot.standardizedFileURL.path

        func parents(of projects: [Project]) -> [String] {
            projects.compactMap { project in
                // Clones go on this Mac, where a folder of another machine has no counterpart.
                guard !project.folderURL.isRemote else { return nil }
                let folder = project.folderURL.standardizedFileURL
                // A worktree-root path is a managed checkout, not somewhere the user keeps repositories.
                guard !isInside(folder.path, rootPath) else { return nil }
                let parent = folder.deletingLastPathComponent().standardizedFileURL.path
                guard parent != homePath, parent != "/" else { return nil }
                return parent
            }
        }

        if let path = mostCommon(parents(of: island.projects)) { return directory(path) }
        if let path = mostCommon(parents(of: workspace.islands.flatMap(\.projects))) { return directory(path) }
        return directory(home.standardizedFileURL.appendingPathComponent("Developer").path)
    }

    private static func isInside(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// Ties go to the path that appears first.
    private static func mostCommon(_ paths: [String]) -> String? {
        var counts: [String: Int] = [:]
        for path in paths { counts[path, default: 0] += 1 }
        var best: (path: String, count: Int)?
        for path in paths {
            let count = counts[path]!
            if best == nil || count > best!.count { best = (path, count) }
        }
        return best?.path
    }

    private static func directory(_ url: URL) -> URL {
        URL(fileURLWithPath: url.standardizedFileURL.path, isDirectory: true)
    }

    private static func directory(_ path: String) -> URL {
        URL(fileURLWithPath: path, isDirectory: true)
    }
}
