import Foundation

/// Gives the panes of a window stable slots, so their tab rows can be reused across worktrees.
///
/// When the window switches worktrees, the first pane takes over the first slot and so on, as far as
/// both have panes. Within a worktree a pane keeps its slot when others are split off or closed.
public struct PaneSlots: Equatable, Sendable {
    public struct Slot: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let pane: Pane
    }

    private var worktree: Worktree.ID?
    private var places: [(pane: Pane.ID, slot: UUID)] = []

    public init() {}

    /// The slots for the worktree's panes, in order. Calling it again for the same panes changes nothing.
    public mutating func slots(for worktree: Worktree) -> [Slot] {
        let isSameWorktree = self.worktree == worktree.id
        let slots = worktree.panes.enumerated().map { index, pane in
            let known = isSameWorktree
                ? places.first { $0.pane == pane.id }?.slot
                : places.indices.contains(index) ? places[index].slot : nil
            return Slot(id: known ?? UUID(), pane: pane)
        }
        self.worktree = worktree.id
        places = slots.map { ($0.pane.id, $0.id) }
        return slots
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.worktree == rhs.worktree && lhs.places.elementsEqual(rhs.places, by: ==)
    }
}
