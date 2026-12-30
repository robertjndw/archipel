import Foundation

/// The order in which a worktree is archived, which is what keeps its uncommitted work: nothing
/// writes into the folder while it is saved, and nothing is deleted before the files are in the
/// archive ref and the entry that points at it is on disk. The app does its part through `Steps`.
@MainActor
public struct WorktreeArchiver {
    public struct Steps {
        /// Moves the worktree into the archive and returns once nothing works in its folder any more.
        public var endSessions: () async throws -> Void
        /// Writes what was saved, and the branch checked out, into the entry and the entry to disk.
        /// False when it couldn't be written.
        public var record: (GitArchiveRecord, _ branch: String?) -> Bool
        /// The repository, or nil once the entry is no longer one of an open project.
        public var repository: () -> URL?
        /// Whether any entry still needs the ref, one in an archived island included.
        public var isReferenced: () -> Bool
        /// The last moment the folder is there.
        public var willDelete: () -> Void
        /// Puts the worktree back in the sidebar. False when that isn't possible.
        public var putBack: () -> Bool

        public init(
            endSessions: @escaping () async throws -> Void,
            record: @escaping (GitArchiveRecord, _ branch: String?) -> Bool,
            repository: @escaping () -> URL?,
            isReferenced: @escaping () -> Bool,
            willDelete: @escaping () -> Void,
            putBack: @escaping () -> Bool
        ) {
            self.endSessions = endSessions
            self.record = record
            self.repository = repository
            self.isReferenced = isReferenced
            self.willDelete = willDelete
            self.putBack = putBack
        }
    }

    private let git: GitClient
    private let steps: Steps

    public init(git: GitClient, steps: Steps) {
        self.git = git
        self.steps = steps
    }

    /// Throws with the worktree back in the sidebar when it could not be archived, and
    /// `CancellationError` when its entry went while git worked. The folder is then left as it is.
    public func archive(id: UUID, at path: URL, in repository: URL) async throws {
        // Agents may still be at work, so this can read a state that changes before the snapshot.
        // saveForArchive asks again once they are stopped; this one is for refusing while nothing
        // has changed yet.
        if let obstacle = await git.archiveObstacle(in: path) {
            throw GitError(message: obstacle)
        }
        try await steps.endSessions()

        // The ref may still hold changes an earlier restore kept aside, so a failure drops it only
        // once this archive has written it.
        var wroteRef = false
        do {
            // Restoring checks the branch out by name, and the stored name lags behind a checkout
            // made in a terminal.
            let branch = await git.currentBranch(in: path)
            let record = try await git.saveForArchive(id: id, in: path)
            wroteRef = true
            guard steps.repository() != nil else {
                await dropUnreferencedRef(id, in: repository)
                throw CancellationError()
            }
            guard steps.record(record, branch) else {
                throw GitError(message: String(localized: "The workspace couldn't be saved, so the folder was kept."))
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw await putBack(id, repository: repository, droppingRef: wroteRef, after: error)
        }

        guard let current = steps.repository() else {
            await dropUnreferencedRef(id, in: repository)
            throw CancellationError()
        }
        steps.willDelete()
        do {
            try await git.removeWorktree(repository: current, path: path, force: true)
        } catch {
            // Only git's bookkeeping failed when the folder is gone. Restoring clears what is left of it.
            guard GitClient.itemExists(at: path) else { return }
            // git may have deleted part of the folder before it gave up, and the ref then holds
            // the only copy of what is missing, so it stays.
            let reason = String(localized: "The folder couldn't be deleted. \(error.localizedDescription) If files are missing from it, they are saved in the repository under \(GitClient.archiveRef(id)).")
            throw await putBack(id, repository: current, droppingRef: false, after: GitError(message: reason))
        }
    }

    /// Returns the error to throw. The ref is dropped only once nothing points at it any more.
    private func putBack(_ id: UUID, repository: URL, droppingRef: Bool, after error: any Error) async -> any Error {
        let isBack = steps.putBack()
        if droppingRef { await dropUnreferencedRef(id, in: repository) }
        guard !isBack, steps.repository() != nil else { return error }
        return GitError(message: error.localizedDescription + " " + String(localized: "The worktree couldn't be put back in the sidebar, so it stays in the archive."))
    }

    private func dropUnreferencedRef(_ id: UUID, in repository: URL) async {
        guard !steps.isReferenced() else { return }
        try? await git.deleteArchiveRef(id: id, in: repository)
    }
}
