import Foundation
import Testing
@testable import UISupport

struct OrbitGeometryTests {
    /// A long stretch of odd times, so the orbit is seen at every slant.
    private let times = stride(from: 0.0, to: 60, by: 0.037)

    @Test func everyMoonStaysInsideTheFrame() {
        for time in times {
            for moon in OrbitGeometry.moons(at: time) + OrbitGeometry.standing(at: time) {
                let farthest = (moon.center.x * moon.center.x + moon.center.y * moon.center.y).squareRoot() + moon.radius
                #expect(farthest <= 0.5, "a moon is cut off at \(time)")
            }
        }
    }

    @Test func theNearestMoonIsDrawnLast() {
        for time in times {
            let moons = OrbitGeometry.moons(at: time)
            #expect(moons.count == OrbitGeometry.moonCount)
            #expect(moons.map(\.radius) == moons.map(\.radius).sorted())
            #expect(moons.map(\.opacity) == moons.map(\.opacity).sorted())
        }
    }

    @Test func noMoonFadesOutOfSight() {
        for time in times {
            for moon in OrbitGeometry.moons(at: time) {
                #expect(moon.opacity >= 0.45)
                #expect(moon.radius >= 0.095)
            }
            #expect(OrbitGeometry.standing(at: time).allSatisfy { $0.opacity >= 0.35 })
        }
    }

    @Test func standingMoonsDoNotMove() {
        let first = OrbitGeometry.standing(at: 0).map(\.center)
        for time in times {
            #expect(OrbitGeometry.standing(at: time).map(\.center) == first)
        }
    }
}
