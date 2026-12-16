import Foundation

/// Where one window is looking. Everything else in the workspace is shared by all windows, so this
/// is all a window owns: which island it shows and which worktree it last showed on each island.
public struct WindowPlace: Codable, Equatable, Sendable, Identifiable {
    /// Kept across launches, since the app remembers each window's frame by it.
    public var id: UUID
    public var selectedIslandID: Island.ID?
    public var selectedWorktreeIDByIsland: [Island.ID: Worktree.ID]

    public init(
        id: UUID = UUID(),
        selectedIslandID: Island.ID? = nil,
        selectedWorktreeIDByIsland: [Island.ID: Worktree.ID] = [:]
    ) {
        self.id = id
        self.selectedIslandID = selectedIslandID
        self.selectedWorktreeIDByIsland = selectedWorktreeIDByIsland
    }

    /// What the window would show. Another window may hold it, in which case this one shows that
    /// instead of the panes; see `Workspace.openWorktreeID(in:)`.
    public var selectedWorktreeID: Worktree.ID? {
        selectedIslandID.flatMap { selectedWorktreeIDByIsland[$0] }
    }
}
