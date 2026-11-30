import Testing
@testable import ChatUI

struct ChatZoomTests {
    @Test func stepsUpAndDownThroughTheStops() {
        #expect(ChatZoom.step(above: 1) == 1.1)
        #expect(ChatZoom.step(below: 1) == 0.9)
        #expect(ChatZoom.step(above: 1.1) == 1.25)
        #expect(ChatZoom.step(below: 1.25) == 1.1)
    }

    @Test func stopsAtTheEnds() {
        #expect(ChatZoom.step(above: 2) == nil)
        #expect(ChatZoom.step(below: 0.8) == nil)
    }

    @Test func aValueBetweenStopsMovesToTheNearestOneInThatDirection() {
        #expect(ChatZoom.step(above: 1.3) == 1.5)
        #expect(ChatZoom.step(below: 1.3) == 1.25)
    }

    @Test func aStoredStopThatLostPrecisionIsNotSteppedOntoAgain() {
        #expect(ChatZoom.step(above: 1.1000000001) == 1.25)
        #expect(ChatZoom.step(below: 0.8999999999) == 0.8)
    }

    @Test func clampsWhatCannotBeDrawn() {
        #expect(ChatZoom.clamped(0) == 1)
        #expect(ChatZoom.clamped(-3) == 1)
        #expect(ChatZoom.clamped(.nan) == 1)
        #expect(ChatZoom.clamped(10) == 2)
        #expect(ChatZoom.clamped(0.1) == 0.8)
        #expect(ChatZoom.clamped(1.25) == 1.25)
    }
}
