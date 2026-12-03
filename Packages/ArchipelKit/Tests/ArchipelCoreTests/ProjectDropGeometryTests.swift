import CoreGraphics
import Foundation
import Testing
@testable import ArchipelCore

struct ProjectDropGeometryTests {
    private let a = makeProject("a"), b = makeProject("b"), c = makeProject("c"), d = makeProject("d")
    private var projects: [Project] { [a, b, c, d] }
    private let list = CGRect(x: 0, y: 100, width: 200, height: 400)

    private func header(_ y: CGFloat) -> CGRect { CGRect(x: 10, y: y, width: 180, height: 20) }
    private func row(_ y: CGFloat) -> CGRect { CGRect(x: 10, y: y, width: 180, height: 30) }

    /// Four sections of a header and one row each, 60 points apart from the list's top. Their
    /// middles are at 130, 190, 250 and, for the last one that ends with its row, 305.
    private var geometry: ProjectDropGeometry {
        var geometry = ProjectDropGeometry(list: list, headers: [:])
        for (index, project) in projects.enumerated() {
            let top = 100 + CGFloat(index) * 60
            geometry.headers[project.id] = header(top)
            geometry.rows[project.id] = [project.worktrees[0].id: row(top + 20)]
        }
        return geometry
    }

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
        let geometry = geometry
        #expect(geometry.position(at: 185, of: reorder(a), among: projects) == 0)
        #expect(geometry.position(at: 195, of: reorder(a), among: projects) == 1)
        #expect(geometry.position(at: 320, of: reorder(a), among: projects) == 3)
        #expect(geometry.position(at: 255, of: reorder(d), among: projects) == 3)
        #expect(geometry.position(at: 245, of: reorder(d), among: projects) == 2)
        #expect(geometry.position(at: 105, of: reorder(d), among: projects) == 0)
    }

    @Test func staysPutUntilThePointerComesBackOverWhatMadeRoom() {
        let geometry = geometry
        // b moved up by 60 to make room, so its middle is shown at 130 now.
        #expect(geometry.position(at: 150, of: reorder(a, at: 1), among: projects) == 1)
        #expect(geometry.position(at: 125, of: reorder(a, at: 1), among: projects) == 0)
        // And c moved down for d: its middle is shown at 310.
        #expect(geometry.position(at: 300, of: reorder(d, at: 2), among: projects) == 2)
        #expect(geometry.position(at: 315, of: reorder(d, at: 2), among: projects) == 3)
    }

    @Test func noPlaceOutsideTheListOrWithoutHeadersInView() {
        #expect(geometry.position(at: 99, of: reorder(a), among: projects) == nil)
        #expect(geometry.position(at: 501, of: reorder(a), among: projects) == nil)
        let scrolledAway = ProjectDropGeometry(list: list, headers: [a.id: header(20)])
        #expect(scrolledAway.position(at: 200, of: reorder(c), among: projects) == nil)
    }

    @Test func collapsedSectionEndsAtItsHeader() {
        var collapsed = d
        collapsed.isExpanded = false
        // d's row frame is left over from before it collapsed: its middle is at 290, not 305.
        let projects = [a, b, c, collapsed]
        #expect(geometry.position(at: 295, of: reorder(a), among: projects) == 3)
        #expect(geometry.position(at: 295, of: reorder(a), among: self.projects) == 2)
    }

    @Test func rowsOfRemovedWorktreesDoNotCount() {
        var geometry = geometry
        geometry.rows[d.id]?[UUID()] = row(450)
        #expect(geometry.position(at: 310, of: reorder(a), among: projects) == 3)
    }

    @Test func sectionsOutOfViewAreAboveOrBelowEverythingInView() {
        // Scrolled down: a and b are above the list, with the frames they had on their way out.
        let scrolledDown = ProjectDropGeometry(
            list: list,
            headers: [a.id: header(70), b.id: header(40), c.id: header(120), d.id: header(180)],
            rows: [c.id: [c.worktrees[0].id: row(140)], d.id: [d.worktrees[0].id: row(200)]]
        )
        #expect(scrolledDown.position(at: 110, of: reorder(d), among: projects) == 2)
        // Scrolled up: c and d are below it, and b runs on past the list's end.
        let scrolledUp = ProjectDropGeometry(
            list: list,
            headers: [a.id: header(100), b.id: header(160)],
            rows: [a.id: [a.worktrees[0].id: row(120)], b.id: [b.worktrees[0].id: row(180)]]
        )
        #expect(scrolledUp.position(at: 300, of: reorder(a), among: projects) == 0)
        #expect(scrolledUp.position(at: 400, of: reorder(a), among: projects) == 1)
    }

    @Test func autoscrollsNearTheEdgesOnly() {
        let geometry = geometry
        let speeds = ProjectDropGeometry.autoscrollSpeeds
        #expect(geometry.autoscrollSpeed(at: 300) == 0)
        #expect(geometry.autoscrollSpeed(at: 136) == 0)
        #expect(geometry.autoscrollSpeed(at: 464) == 0)
        // Deeper into the zone is faster, and past the edge it is as fast as it gets.
        let shallow = geometry.autoscrollSpeed(at: 130), deep = geometry.autoscrollSpeed(at: 105)
        #expect(shallow < 0 && deep < shallow)
        #expect(geometry.autoscrollSpeed(at: 100) == -speeds.upperBound)
        #expect(geometry.autoscrollSpeed(at: 40) == -speeds.upperBound)
        #expect(geometry.autoscrollSpeed(at: 470) > 0)
        #expect(geometry.autoscrollSpeed(at: 560) == speeds.upperBound)
    }
}
