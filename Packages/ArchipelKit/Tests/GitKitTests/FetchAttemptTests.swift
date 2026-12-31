import Foundation
import Testing
@testable import GitKit

struct FetchAttemptTests {
    private let start = ContinuousClock.now

    @Test func theFirstIsDueAtOnceAndTheNextAfterTheInterval() {
        var attempt = FetchAttempt()
        #expect(attempt.isDue(at: start))
        attempt.ended(successfully: true, at: start)
        #expect(!attempt.isDue(at: start + .seconds(299)))
        #expect(attempt.isDue(at: start + .seconds(300)))
    }

    @Test func aFailedOneIsTriedAgainSoonAndBacksOffToTheInterval() {
        var attempt = FetchAttempt()
        var waits: [Duration] = []
        for _ in 1...12 {
            attempt.ended(successfully: false, at: start)
            waits.append(attempt.wait)
        }
        #expect(waits.prefix(5) == [.seconds(30), .seconds(60), .seconds(120), .seconds(240), .seconds(300)])
        #expect(waits.allSatisfy { $0 <= FetchAttempt.interval })
        #expect(!attempt.isDue(at: start + .seconds(299)))

        attempt.ended(successfully: true, at: start)
        #expect(attempt.failures == 0)
        attempt.ended(successfully: false, at: start)
        #expect(attempt.isDue(at: start + .seconds(30)))
    }
}
