import CoreGraphics
import Testing
@testable import ArchipelCore

struct PaneDropTests {
    /// Tabs a and b in the left pane, c alone in the middle and d alone on the right.
    var worktree: Worktree
    let a = Tab(content: .diff(path: "a", staged: false)), b = Tab(content: .diff(path: "b", staged: false))
    let c = Tab(content: .diff(path: "c", staged: false)), d = Tab(content: .diff(path: "d", staged: false))

    init() {
        var worktree = makeWorktree()
        worktree.panes = [[a, b], [c], [d]].map { Pane(tabs: $0, selectedTabID: $0[0].id) }
        self.worktree = worktree
    }

    func drop(_ tab: Tab, at x: CGFloat, over pane: Int, room: CGFloat = 1500, canSplit: Bool = true) -> PaneDrop? {
        PaneDrop.resolve(
            x: x, width: 500, room: room, minimumPaneWidth: 260,
            tab: tab.id, pane: worktree.panes[pane].id, in: worktree, canSplit: canSplit
        )
    }

    @Test(arguments: [(0, PaneDrop.split(.left)), (149, .split(.left)), (151, .move), (349, .move), (351, .split(.right)), (500, .split(.right))])
    func theSidesSplitAndTheMiddleMoves(x: CGFloat, expected: PaneDrop) {
        #expect(drop(a, at: x, over: 0) == expected)
        #expect(drop(a, at: x, over: 1) == expected)
    }

    @Test(arguments: [0, 250, 500])
    func aPanesOnlyTabHasNothingToDoInItsOwnPane(x: CGFloat) {
        #expect(drop(c, at: x, over: 1) == nil)
    }

    @Test func theLastTabStaysInItsOwnPaneOnceItIsSelected() {
        #expect(drop(b, at: 250, over: 0) == .move)
        var selected = self
        selected.worktree.panes[0].selectedTabID = b.id
        #expect(selected.drop(b, at: 250, over: 0) == nil)
        #expect(selected.drop(b, at: 0, over: 0, canSplit: false) == nil)
        #expect(selected.drop(b, at: 0, over: 0) == .split(.left))
        #expect(selected.drop(b, at: 250, over: 1) == .move)
    }

    @Test func aPanesOnlyTabMovesPastItsNeighborButNotToWhereItIs() {
        #expect(drop(c, at: 0, over: 0) == .split(.left))
        #expect(drop(c, at: 500, over: 0) == .move)
        #expect(drop(c, at: 0, over: 2) == .move)
        #expect(drop(c, at: 500, over: 2) == .split(.right))
    }

    @Test func withoutWidthForAnotherPaneAllOfItIsTheMiddle() {
        #expect(drop(a, at: 0, over: 0, room: 1040) == .split(.left))
        #expect(drop(a, at: 0, over: 0, room: 1039) == .move)
        // The pane it leaves closes, so there are no more panes than before.
        #expect(drop(d, at: 0, over: 0, room: 780) == .split(.left))
    }

    @Test func aPaneThatCannotBeSplitStillTakesTheTab() {
        #expect(drop(a, at: 0, over: 1, canSplit: false) == .move)
    }

    @Test func aTabOfAnotherWorktreeIsRefused() {
        #expect(drop(Tab(content: .diff(path: "x", staged: false)), at: 0, over: 0) == nil)
        #expect(PaneDrop.resolve(
            x: 0, width: 500, room: 1500, minimumPaneWidth: 260, tab: a.id, pane: .init(), in: worktree, canSplit: true
        ) == nil)
    }
}
