import CoreGraphics
import Testing
@testable import ArchipelCore

struct PaneSightTests {
    let pane = CGRect(x: 100, y: 100, width: 800, height: 600)

    @Test func aPaneNothingLiesOverIsInSight() {
        #expect(PaneSight.isInSight(pane, behind: []))
        #expect(PaneSight.isInSight(pane, behind: [CGRect(x: 900, y: 0, width: 500, height: 900)]))
        #expect(!PaneSight.isInSight(.zero, behind: []))
    }

    @Test func aSliverIsNotInSightButASmallOverlapIs() {
        #expect(!PaneSight.isInSight(pane, behind: [CGRect(x: 130, y: 0, width: 1200, height: 900)]))
        #expect(!PaneSight.isInSight(pane, behind: [CGRect(x: 0, y: 0, width: 2000, height: 2000)]))
        #expect(PaneSight.isInSight(pane, behind: [CGRect(x: 700, y: 0, width: 1200, height: 900)]))
    }

    @Test func overlappingWindowsAreNotCountedTwice() {
        let left = CGRect(x: 0, y: 0, width: 400, height: 900)
        #expect(PaneSight.isInSight(pane, behind: [left, left]))
        #expect(!PaneSight.isInSight(pane, behind: [left, CGRect(x: 700, y: 0, width: 400, height: 900)]))
    }
}
