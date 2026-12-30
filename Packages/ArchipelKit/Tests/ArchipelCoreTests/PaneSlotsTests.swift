import Foundation
import Testing
@testable import ArchipelCore

struct PaneSlotsTests {
    private func worktree(panes count: Int) -> Worktree {
        var worktree = makeWorktree()
        worktree.panes = (0..<count).map { _ in Pane() }
        return worktree
    }

    @Test func thePlaceStaysWhenTheWindowGoesToAnotherWorktree() {
        var slots = PaneSlots()
        let first = slots.slots(for: worktree(panes: 1))
        let second = slots.slots(for: worktree(panes: 1))
        #expect(first.map(\.id) == second.map(\.id))
        #expect(first.map(\.pane.id) != second.map(\.pane.id))
    }

    @Test func askingAgainChangesNothing() {
        var slots = PaneSlots()
        let shown = worktree(panes: 3)
        let ids = slots.slots(for: shown).map(\.id)
        let before = slots
        #expect(slots.slots(for: shown).map(\.id) == ids)
        #expect(slots == before)
        #expect(Set(ids).count == 3)
    }

    @Test func aPaneKeepsItsPlaceWhenTheOneBeforeItCloses() {
        var slots = PaneSlots()
        var shown = worktree(panes: 3)
        let ids = slots.slots(for: shown).map(\.id)
        shown.panes.removeFirst()
        #expect(slots.slots(for: shown).map(\.id) == Array(ids.dropFirst()))
    }

    @Test func aPaneSplitOffInTheMiddleGetsAPlaceOfItsOwn() {
        var slots = PaneSlots()
        var shown = worktree(panes: 2)
        let ids = slots.slots(for: shown).map(\.id)
        shown.panes.insert(Pane(), at: 1)
        let after = slots.slots(for: shown).map(\.id)
        #expect([after[0], after[2]] == ids)
        #expect(!ids.contains(after[1]))
    }

    @Test func aWorktreeWithAnotherNumberOfPanesStartsOver() {
        var slots = PaneSlots()
        let one = slots.slots(for: worktree(panes: 1)).map(\.id)
        let two = slots.slots(for: worktree(panes: 2)).map(\.id)
        #expect(Set(one + two).count == 3)
        #expect(Set(slots.slots(for: worktree(panes: 1)).map(\.id)).isDisjoint(with: two))
    }
}
