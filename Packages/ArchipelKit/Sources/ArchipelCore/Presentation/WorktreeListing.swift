import Foundation

/// Which worktrees an island's list shows under which project. The list animates a worktree that
/// comes or goes, and nothing about its projects: those are dragged into place, or arrive with
/// all their rows at once.
public struct WorktreeListing: Equatable, Sendable {
    private let worktrees: [Project.ID: Set<Worktree.ID>]

    public init(_ projects: [Project]) {
        worktrees = Dictionary(projects.map { ($0.id, Set($0.worktrees.map(\.id))) }) { first, _ in first }
    }

    /// False before anything was shown, and when the island's projects changed too.
    public func isSameProjectsWithOtherWorktrees(than old: Self?) -> Bool {
        guard let old, old.worktrees.keys == worktrees.keys else { return false }
        return old != self
    }
}
