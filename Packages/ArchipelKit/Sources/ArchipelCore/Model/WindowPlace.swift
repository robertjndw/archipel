import Foundation

/// Where one window is looking and how it is laid out. Everything else in the workspace is shared by
/// all windows, so this is all a window owns: which island it shows, which worktree it last showed
/// on each island, and which of its columns are open.
public struct WindowPlace: Codable, Equatable, Sendable, Identifiable {
    /// Kept across launches, since the app remembers each window's frame by it.
    public var id: UUID
    public var selectedIslandID: Island.ID?
    public var selectedWorktreeIDByIsland: [Island.ID: Worktree.ID]
    /// Nil in files from before it was saved. The window then starts out like a new one.
    public var layout: WindowLayout?

    public init(
        id: UUID = UUID(),
        selectedIslandID: Island.ID? = nil,
        selectedWorktreeIDByIsland: [Island.ID: Worktree.ID] = [:],
        layout: WindowLayout? = nil
    ) {
        self.id = id
        self.selectedIslandID = selectedIslandID
        self.selectedWorktreeIDByIsland = selectedWorktreeIDByIsland
        self.layout = layout
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        selectedIslandID = try c.decodeIfPresent(Island.ID.self, forKey: .selectedIslandID)
        selectedWorktreeIDByIsland = try c.decode([Island.ID: Worktree.ID].self, forKey: .selectedWorktreeIDByIsland)
        // A layout this build cannot read is no reason to lose the window.
        layout = (try? c.decodeIfPresent(WindowLayout.self, forKey: .layout)) ?? nil
    }

    /// What the window would show. Another window may hold it, in which case this one shows that
    /// instead of the panes; see `Workspace.openWorktreeID(in:)`.
    public var selectedWorktreeID: Worktree.ID? {
        selectedIslandID.flatMap { selectedWorktreeIDByIsland[$0] }
    }
}

public struct WindowLayout: Codable, Equatable, Sendable {
    public var isSidebarCollapsed: Bool
    public var showsInspector: Bool
    /// The inspector's own name for the tab.
    public var inspectorTab: String

    public init(isSidebarCollapsed: Bool, showsInspector: Bool, inspectorTab: String) {
        self.isSidebarCollapsed = isSidebarCollapsed
        self.showsInspector = showsInspector
        self.inspectorTab = inspectorTab
    }
}
