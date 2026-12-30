import CoreGraphics

public enum PaneSide: Hashable, Sendable {
    case left, right
}

/// What letting a dragged tab go over a pane's content does.
public enum PaneDrop: Hashable, Sendable {
    /// Puts it into a new pane on that side.
    case split(PaneSide)
    /// Moves it into the pane, after its other tabs.
    case move

    /// How much of the pane's width at either end stands for that side.
    static let sideShare: CGFloat = 0.3

    /// `x` and `width` are the pointer's place in the pane and the pane's width, `room` the width
    /// of all panes together. A side that can't be split counts to the middle. Nil when nothing
    /// would change, or when the tab is not one of the worktree's.
    public static func resolve(
        x: CGFloat,
        width: CGFloat,
        room: CGFloat,
        minimumPaneWidth: CGFloat,
        tab: Tab.ID,
        pane: Pane.ID,
        in worktree: Worktree,
        canSplit: Bool
    ) -> PaneDrop? {
        guard let source = worktree.panes.first(where: { $0.tabs.contains { $0.id == tab } }),
              worktree.paneIndex(id: pane) != nil else { return nil }
        let side: PaneSide? = if x < width * sideShare { .left } else if x > width * (1 - sideShare) { .right } else { nil }
        // A split gives every pane the same width, so what counts is the room for all of them and
        // not how wide this one is now.
        let count = worktree.panes.count + (source.tabs.count == 1 ? 0 : 1)
        if let side, canSplit, room / CGFloat(count) >= minimumPaneWidth,
           worktree.splittingMovesTab(id: tab, beside: pane, on: side) { return .split(side) }
        let isInPlace = source.id == pane && source.tabs.last?.id == tab && source.selectedTabID == tab
        return isInPlace ? nil : .move
    }
}
