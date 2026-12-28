import ArchipelCore
import Testing

struct KeyboardMoveTests {
    private func holders(givingItUpFor move: KeyboardMove) -> Set<KeyboardHolder> {
        Set(KeyboardHolder.allCases.filter(move.takesKeyboard))
    }

    @Test func goingToATabTakesTheKeyboardFromAnythingElse() {
        #expect(holders(givingItUpFor: .wentToTab) == [.nobody, .otherTab, .textField, .list])
    }

    @Test func clickingIntoAPaneLeavesAFieldBeingEditedAlone() {
        #expect(holders(givingItUpFor: .enteredPane) == [.nobody, .otherTab, .list])
    }

    @Test func aTabThatCameToTheFrontByItselfOnlyFollowsTheTabBeforeIt() {
        #expect(holders(givingItUpFor: .tabChanged) == [.nobody, .otherTab])
    }

    @Test func movingThroughTheSidebarWithTheKeysLeavesTheKeyboardThere() {
        #expect(holders(givingItUpFor: .browsing).isEmpty)
    }
}
