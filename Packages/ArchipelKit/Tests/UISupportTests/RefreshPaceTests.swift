import Testing
@testable import UISupport

struct RefreshPaceTests {
    private func wait(_ pace: RefreshPace, age: Duration?, isFirst: Bool, background: Duration? = .seconds(10)) -> Duration? {
        pace.wait(interval: .seconds(3), background: background, age: age, isFirst: isFirst)
    }

    @Test func theAppInFrontComesBeforeWhatIsInSight() {
        #expect(RefreshPace(isActive: true, isInSight: false) == .active)
        #expect(RefreshPace(isActive: false, isInSight: true) == .beside)
        #expect(RefreshPace(isActive: false, isInSight: false) == .hidden)
    }

    @Test(arguments: [RefreshPace.active, .beside, .hidden])
    func theFirstLoadNeverWaits(pace: RefreshPace) {
        #expect(wait(pace, age: nil, isFirst: true, background: nil) == .zero)
    }

    @Test func comingBackToTheAppRefreshesAtOnceAndThenByTheInterval() {
        #expect(wait(.active, age: .seconds(1), isFirst: true) == .zero)
        #expect(wait(.active, age: .zero, isFirst: false) == .seconds(3))
    }

    @Test func besideAnotherAppItGoesOnMoreSlowly() {
        #expect(wait(.beside, age: .seconds(1), isFirst: true) == .seconds(9))
        #expect(wait(.beside, age: .zero, isFirst: false) == .seconds(10))
        // Uncovered after a while.
        #expect(wait(.beside, age: .seconds(60), isFirst: true) == .zero)
        #expect(wait(.beside, age: .zero, isFirst: false, background: nil) == nil)
        // Never faster than in front.
        #expect(wait(.beside, age: .zero, isFirst: false, background: .seconds(1)) == .seconds(3))
    }

    @Test func nothingRunsForAWindowNobodySees() {
        #expect(wait(.hidden, age: .seconds(600), isFirst: true) == nil)
    }
}
