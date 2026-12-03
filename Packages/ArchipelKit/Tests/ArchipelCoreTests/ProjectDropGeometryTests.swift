import CoreGraphics
import Foundation
import Testing
@testable import ArchipelCore

struct ProjectDropGeometryTests {
    private let a = makeProject("a"), b = makeProject("b"), c = makeProject("c"), d = makeProject("d")
    private var projects: [Project] { [a, b, c, d] }

    /// Four sections of 60 points each from the list's top, all in view. Their middles are at 30,
    /// 90, 150 and 210.
    private let geometry = ProjectDropGeometry(
        sections: [0..<60, 60..<120, 120..<180, 180..<240], visible: 0...400
    )

    private func reorder(_ project: Project, at position: Int? = nil) -> ProjectReorder {
        let origin = projects.firstIndex(of: project)!
        var reorder = ProjectReorder(project: project.id, origin: origin, gap: 60)
        reorder.position = position ?? origin
        return reorder
    }

    @Test func othersBetweenOriginAndLandingMakeRoom() {
        let down = reorder(a, at: 2)
        #expect(projects.indices.map(down.shift(ofProjectAt:)) == [0, -60, -60, 0])
        let up = reorder(d, at: 1)
        #expect(projects.indices.map(up.shift(ofProjectAt:)) == [0, 60, 60, 0])
        let resting = reorder(b)
        #expect(!resting.changesOrder && projects.indices.allSatisfy { resting.shift(ofProjectAt: $0) == 0 })
    }

    @Test func landsBeforeTheProjectAfterItsPlace() {
        #expect(reorder(a, at: 1).target(among: projects) == c.id)
        #expect(reorder(a, at: 3).target(among: projects) == nil)
        #expect(reorder(d, at: 2).target(among: projects) == c.id)
        #expect(reorder(d, at: 0).target(among: projects) == a.id)
        #expect(reorder(c, at: 1).target(among: projects) == b.id)
    }

    @Test func passesASectionAtItsMiddle() {
        #expect(geometry.position(at: 85, of: reorder(a)) == 0)
        #expect(geometry.position(at: 95, of: reorder(a)) == 1)
        #expect(geometry.position(at: 250, of: reorder(a)) == 3)
        #expect(geometry.position(at: 155, of: reorder(d)) == 3)
        #expect(geometry.position(at: 145, of: reorder(d)) == 2)
        #expect(geometry.position(at: 5, of: reorder(d)) == 0)
    }

    @Test func staysPutUntilThePointerComesBackOverWhatMadeRoom() {
        // b moved up by 60 to make room, so its middle is shown at 30 now.
        #expect(geometry.position(at: 50, of: reorder(a, at: 1)) == 1)
        #expect(geometry.position(at: 25, of: reorder(a, at: 1)) == 0)
        // And c moved down for d: its middle is shown at 210.
        #expect(geometry.position(at: 200, of: reorder(d, at: 2)) == 2)
        #expect(geometry.position(at: 215, of: reorder(d, at: 2)) == 3)
    }

    @Test func noPlaceOutsideTheList() {
        #expect(geometry.position(at: -1, of: reorder(a)) == nil)
        #expect(geometry.position(at: 401, of: reorder(a)) == nil)
    }

    @Test func sectionTallerThanTheListStillHasAMiddle() {
        // Scrolled into the middle of b, which is taller than the list: no header is in view.
        let tall = ProjectDropGeometry(
            sections: [0..<60, 60..<1260, 1260..<1320, 1320..<1380], visible: 600...1000
        )
        #expect(tall.position(at: 640, of: reorder(d)) == 1)
        #expect(tall.position(at: 700, of: reorder(d)) == 2)
        #expect(tall.position(at: 640, of: reorder(a)) == 0)
        #expect(tall.position(at: 700, of: reorder(a)) == 1)
    }

    @Test func autoscrollsNearTheEdgesOnly() {
        let speeds = ProjectDropGeometry.autoscrollSpeeds
        #expect(geometry.autoscrollSpeed(at: 200) == 0)
        #expect(geometry.autoscrollSpeed(at: 36) == 0)
        #expect(geometry.autoscrollSpeed(at: 364) == 0)
        // Deeper into the zone is faster, and past the edge it is as fast as it gets.
        let shallow = geometry.autoscrollSpeed(at: 30), deep = geometry.autoscrollSpeed(at: 5)
        #expect(shallow < 0 && deep < shallow)
        #expect(geometry.autoscrollSpeed(at: 0) == -speeds.upperBound)
        #expect(geometry.autoscrollSpeed(at: -60) == -speeds.upperBound)
        #expect(geometry.autoscrollSpeed(at: 370) > 0)
        #expect(geometry.autoscrollSpeed(at: 460) == speeds.upperBound)
    }
}
