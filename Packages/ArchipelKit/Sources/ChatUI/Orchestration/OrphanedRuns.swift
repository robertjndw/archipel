import ArchipelCore
import Foundation
import GitKit
import RemoteFolderKit

/// Removing the files of runs no tab shows any more, along with their snapshots. Those hold every
/// file the run saw, and once its file is gone nothing says where they are.
public enum OrphanedRuns {
    /// Which runs a sweep is about, by where their worktree is.
    public enum Place: Sendable, Equatable {
        /// This Mac, and machines that are none of `known`. Their snapshots are out of reach for good.
        case thisMac(known: Set<UUID>)
        /// A machine that is connected.
        case machine(UUID)

        func covers(_ root: URL?) -> Bool {
            let machine = root.flatMap(RemotePath.init)?.machine
            return switch self {
            case .thisMac(let known): machine.map { !known.contains($0) } ?? true
            case .machine(let id): machine == id
            }
        }
    }

    /// `cutoff` spares what was written after it. Returns false when the machine went away in the
    /// middle, which leaves the rest for another time.
    public static func remove(from store: RunStore, keeping kept: Set<UUID>, writtenBefore cutoff: Date, in place: Place, git: GitClient) async -> Bool {
        for id in (try? store.storedRunIDs()) ?? [] where !kept.contains(id) {
            let file = store.directory(for: id).appending(path: "run.json")
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard let modified, modified < cutoff else { continue }
            let root = (try? store.load(id))?.workspaceRoot
            guard place.covers(root) else { continue }
            if let root {
                do {
                    try await git.deleteRefs(under: GitClient.checkpointRefPrefix(runID: id), in: root)
                } catch {
                    if case .machine = place, !(error is GitError), !isGone(error) { return false }
                }
            }
            try? store.delete(id)
        }
        return true
    }

    /// The worktree isn't there any more, or has no git to ask.
    private static func isGone(_ error: any Error) -> Bool {
        switch error {
        case RemoteCommandError.folderNotFound, RemoteCommandError.programNotFound: true
        default: false
        }
    }
}
