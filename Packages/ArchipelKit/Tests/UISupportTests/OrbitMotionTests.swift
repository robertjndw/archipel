import AppKit
import SwiftUI
import Testing
@testable import UISupport

struct OrbitTrackTests {
    private let tracks: [(track: OrbitTrack, pose: @Sendable (TimeInterval) -> [OrbitMoon])] = [
        (.circling, { OrbitGeometry.moons(at: $0) }),
        (.standing, { OrbitGeometry.standing(at: $0) }),
    ]

    @Test func aRoundEndsWhereItBegan() throws {
        for (track, _) in tracks {
            #expect(track.poses.count == OrbitGeometry.moonCount)
            for poses in track.poses {
                #expect(distance(try #require(poses.first), try #require(poses.last)) < 0.0001)
            }
        }
    }

    /// Core Animation moves the moons in straight lines from pose to pose. At the largest size,
    /// 40 points, the difference to the real path has to stay below a tenth of a point.
    @Test func theMoonsKeepToTheirPathBetweenPoses() {
        for (track, pose) in tracks {
            for (index, poses) in track.poses.enumerated() {
                let step = track.duration / Double(poses.count - 1)
                for (number, pair) in zip(poses, poses.dropFirst()).enumerated() {
                    // In a later round, so that this also covers the rounds joining up.
                    let time = 7 * track.duration + (Double(number) + 0.5) * step
                    let between = OrbitMoon(
                        center: CGPoint(x: (pair.0.center.x + pair.1.center.x) / 2, y: (pair.0.center.y + pair.1.center.y) / 2),
                        radius: (pair.0.radius + pair.1.radius) / 2,
                        opacity: (pair.0.opacity + pair.1.opacity) / 2
                    )
                    #expect(distance(between, pose(time)[index]) < 0.0025, "moon \(index) at \(time)")
                }
            }
        }
    }

    @Test func indicatorsThatAppearAtDifferentTimesAreInStep() {
        for (track, _) in tracks {
            for (first, second) in [(100_000.0, 100_000.4), (5, 987_654.3)] {
                let rounds = (track.start(at: second) - track.start(at: first)) / track.duration
                #expect(abs(rounds - rounds.rounded()) < 0.0001)
                #expect(track.start(at: second) <= second)
                #expect(second - track.start(at: second) < track.duration)
            }
        }
    }

    private func distance(_ one: OrbitMoon, _ other: OrbitMoon) -> Double {
        max(
            hypot(one.center.x - other.center.x, one.center.y - other.center.y),
            abs(one.radius - other.radius),
            abs(one.opacity - other.opacity) / 4
        )
    }
}

@MainActor
struct OrbitViewTests {
    private let black = CGColor(gray: 0, alpha: 1), white = CGColor(gray: 1, alpha: 1)

    @Test func everyMoonRepeatsForAsLongAsTheViewIsThere() throws {
        let view = OrbitView()
        view.look = OrbitView.Look(side: 16, isStanding: false, color: black)
        for moon in view.moons {
            let round = try #require(moon.animation(forKey: OrbitView.animationKey))
            #expect(round.repeatCount == .infinity)
            #expect(round.duration == OrbitGeometry.period)
            #expect(!round.isRemovedOnCompletion)
        }
    }

    @Test func aViewPutIntoAWindowAgainStillMoves() {
        let view = OrbitView()
        view.look = OrbitView.Look(side: 16, isStanding: false, color: black)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 50, height: 50), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        view.removeFromSuperview()
        view.moons.forEach { $0.removeAllAnimations() }
        window.contentView?.addSubview(view)
        #expect(view.moons.allSatisfy { $0.animation(forKey: OrbitView.animationKey) != nil })
    }

    @Test func aNewColorLeavesTheMotionAlone() {
        let view = OrbitView()
        view.look = OrbitView.Look(side: 16, isStanding: false, color: black)
        let before = view.moons.map { $0.animation(forKey: OrbitView.animationKey) }
        view.look?.color = white
        #expect(view.moons.allSatisfy { $0.backgroundColor == white })
        #expect(zip(view.moons, before).allSatisfy { $0.animation(forKey: OrbitView.animationKey) === $1 })
    }

    @Test func reduceMotionSwapsTheMotionWhileItRuns() {
        let view = OrbitView()
        view.look = OrbitView.Look(side: 16, isStanding: false, color: black)
        view.look?.isStanding = true
        #expect(view.moons.allSatisfy { $0.animation(forKey: OrbitView.animationKey)?.duration == OrbitGeometry.standingPeriod })
    }

    @Test func aClickOnTheIndicatorPressesTheButtonAroundIt() throws {
        var presses = 0
        let button = Button { presses += 1 } label: { OrbitIndicator() }.buttonStyle(.plain)
        let host = NSHostingView(rootView: button)
        let window = NSWindow(contentRect: .init(x: -9000, y: -9000, width: 32, height: 32), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        // SwiftUI ignores clicks in a window that is not ordered in.
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 16, y: 16), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
        }
        #expect(presses == 1)
    }
}
