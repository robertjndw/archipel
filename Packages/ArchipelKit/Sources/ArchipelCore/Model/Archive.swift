import Foundation

/// A worktree taken out of the sidebar with its folder deleted. Everything else about it (sessions
/// with their agent conversation ids, panes) stays, so restoring brings it back as it was.
public struct ArchivedWorktree: Codable, Equatable, Identifiable, Sendable {
    public var worktree: Worktree
    /// Where it sat among its project's worktrees, counting the archived ones as still in their
    /// places. That way several come back in the order they had, whichever returns first. Removing a
    /// listed worktree does not renumber these, so one can then come back a place too far down.
    public var index: Int
    public var archivedAt: Date
    /// The commit that was checked out. Nil until the app has saved it, and for a folder that is not a repository.
    public var head: String?
    /// The commit holding the uncommitted and untracked files, nil when the folder was clean.
    public var snapshot: String?
    /// Head of the merged pull request, kept so a squash-merged branch can still be recognised
    /// as merged when it is deleted from the archive later.
    public var mergedHead: String?

    public var id: Worktree.ID { worktree.id }

    public init(
        worktree: Worktree,
        index: Int,
        archivedAt: Date = Date(),
        head: String? = nil,
        snapshot: String? = nil,
        mergedHead: String? = nil
    ) {
        self.worktree = worktree
        self.index = index
        self.archivedAt = archivedAt
        self.head = head
        self.snapshot = snapshot
        self.mergedHead = mergedHead
    }
}

/// An island hidden from the switcher. Nothing on disk changes, so the island keeps its projects as they are.
public struct ArchivedIsland: Codable, Equatable, Identifiable, Sendable {
    public var island: Island
    /// Where it sat in the switcher.
    public var index: Int
    /// The worktree the island had selected, so it opens on the same one when it comes back.
    public var selectedWorktreeID: Worktree.ID?
    public var archivedAt: Date

    public var id: Island.ID { island.id }

    public init(island: Island, index: Int, selectedWorktreeID: Worktree.ID? = nil, archivedAt: Date = Date()) {
        self.island = island
        self.index = index
        self.selectedWorktreeID = selectedWorktreeID
        self.archivedAt = archivedAt
    }
}
