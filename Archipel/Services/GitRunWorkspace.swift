import ArchipelCore
import Foundation
import GitKit

/// The worktree an orchestrator run works in, as far as the run needs to know it: where it is,
/// which branch it is on, and how to mark a point it can come back to.
struct GitRunWorkspace: RunWorkspace {
    let root: URL
    let git: GitClient

    func branch() async -> String? {
        await git.currentBranch(in: root)
    }

    func checkpoint(mode: CheckpointMode, runID: UUID, index: Int, message: String) async throws -> String {
        // The first checkpoint is where the run starts from, taken before any task ran. Whatever is
        // uncommitted then is the user's own work, which a run must not commit under its name, so
        // the starting point is a snapshot in either mode.
        if mode == .commits, index == 0, let obstacle = await git.obstacleToCommitting(in: root) {
            // Committing stages everything, so whatever is uncommitted now would land in the
            // run's first commit under the run's name. The run waits until that is sorted out.
            throw GitError(message: String(localized: "\(obstacle) Commit or stash first, or let this run use snapshots instead of commits."))
        }
        if mode == .snapshots || index == 0 {
            return try await git.snapshotCheckpoint(ref: GitClient.checkpointRef(runID: runID, index: index), message: message, in: root)
        }
        return try await git.commitCheckpoint(message: message, in: root)
    }
}
