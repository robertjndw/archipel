import Testing
@testable import ArchipelCore

struct RowRevealTests {
    @Test func aRowThatShowsNeedsNoScroll() {
        #expect(RowReveal.start(showing: 100...140, visible: 100...500) == nil)
        #expect(RowReveal.start(showing: 460...500.4, visible: 100...500) == nil)
    }

    @Test func scrollsJustFarEnough() {
        #expect(RowReveal.start(showing: 60...100, visible: 80...480) == 60)
        #expect(RowReveal.start(showing: 480...520, visible: 100...500) == 120)
    }

    @Test func aRowTallerThanTheListShowsItsTop() {
        #expect(RowReveal.start(showing: 300...800, visible: 0...200) == 300)
        #expect(RowReveal.start(showing: 300...800, visible: 300...500) == nil)
    }
}
