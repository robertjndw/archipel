import Testing
@testable import UISupport

/// Where a pane's content sits while its width is held and the pane grows or shrinks around it.
struct HeldContentAlignmentTests {
    @Test func textStaysAtTheEdge() {
        #expect(HeldContentAlignment.leading.offset(of: 600, in: 860) == 0)
    }

    @Test func aPageInTheMiddleStaysThere() {
        #expect(HeldContentAlignment.center.offset(of: 600, in: 860) == 130)
    }

    @Test func aColumnThatFitsStaysInTheMiddle() {
        #expect(HeldContentAlignment.column(500).offset(of: 600, in: 860) == 130)
    }

    @Test func aColumnWiderThanThePaneStaysAtTheEdge() {
        #expect(HeldContentAlignment.column(1000).offset(of: 600, in: 860) == 0)
    }

    /// Laid out at 600 it starts at the edge, and in 860 it will be centered with 30 on each side.
    @Test func aColumnThatStartsToFitMovesByTheRoomItGets() {
        #expect(HeldContentAlignment.column(800).offset(of: 600, in: 860) == 30)
    }

    @Test func contentAsWideAsItsPaneIsNotMoved() {
        for alignment in [HeldContentAlignment.leading, .center, .column(700)] {
            #expect(alignment.offset(of: 860, in: 860) == 0)
        }
    }
}
