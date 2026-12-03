import CoreGraphics
import Foundation

/// A project picked up to be put somewhere else in its island. The others make room for it: those
/// between where it was and where it would land move by its height, which leaves a gap at the place
/// it would land.
public struct ProjectReorder: Equatable, Sendable {
    public let project: Project.ID
    /// Its index among the island's projects, which is also its place among the others.
    public let origin: Int
    /// Its place among the others if it were let go now. Equal to `origin` while nothing would change.
    public var position: Int
    /// The height it takes up while dragged, spacing included: how far the others move.
    public var gap: CGFloat

    public init(project: Project.ID, origin: Int, gap: CGFloat) {
        self.project = project
        self.origin = origin
        self.position = origin
        self.gap = gap
    }

    public var changesOrder: Bool { position != origin }

    /// How far the project at `index` of the island's projects is moved out of its place, positive
    /// downwards. The picked up project itself stays where it is, out of sight.
    public func shift(ofProjectAt index: Int) -> CGFloat {
        guard index != origin else { return 0 }
        let place = index < origin ? index : index - 1
        if (origin..<max(position, origin)).contains(place) { return -gap }
        if (position..<max(position, origin)).contains(place) { return gap }
        return 0
    }

    /// The project it would land right before, nil for last.
    public func target(among projects: [Project]) -> Project.ID? {
        let index = position < origin ? position : position + 1
        return projects.indices.contains(index) ? projects[index].id : nil
    }
}

/// One island's list as a project drag sees it, in the list's own coordinates with y growing
/// downwards: where each project's section is laid out, scrolled into view or not, and which part
/// of the list is in view.
public struct ProjectDropGeometry: Equatable, Sendable {
    /// The island's projects' sections in their order, each from the top of its header to where
    /// the next one starts.
    public var sections: [Range<CGFloat>]
    /// The part of the list that shows, between the bars above and below it.
    public var visible: ClosedRange<CGFloat>

    public init(sections: [Range<CGFloat>], visible: ClosedRange<CGFloat>) {
        self.sections = sections
        self.visible = visible
    }

    /// The place among the others a project dragged to `y` would take: after every section whose
    /// middle, where it is shown right now, is above `y`. Going by what is shown is what keeps it
    /// steady: a section that made room has moved past the pointer by the dragged one's height, so
    /// the pointer has to come all the way back over its middle to undo that. Nil outside the list.
    public func position(at y: CGFloat, of reorder: ProjectReorder) -> Int? {
        guard sections.indices.contains(reorder.origin), visible.contains(y) else { return nil }
        let others = sections.indices.filter { $0 != reorder.origin }
        let place = others.firstIndex { index in
            let section = sections[index]
            return (section.lowerBound + section.upperBound) / 2 + reorder.shift(ofProjectAt: index) >= y
        }
        return place ?? others.count
    }

    // MARK: Scrolling while dragging

    /// How close to the list's top or bottom a drag has to be for the list to scroll.
    public static let autoscrollZone: CGFloat = 36
    static let autoscrollSpeeds: ClosedRange<CGFloat> = 120...1100

    /// How fast the list should scroll for a drag at `y`, in points per second: negative towards
    /// the top, zero away from both edges. Faster the nearer the edge, and at full speed past it,
    /// so a drag held over the bar above or below the list keeps scrolling.
    public func autoscrollSpeed(at y: CGFloat) -> CGFloat {
        // A list shorter than two zones has its zones meet in the middle.
        let zone = min(Self.autoscrollZone, (visible.upperBound - visible.lowerBound) / 2)
        guard zone > 0 else { return 0 }
        let speeds = Self.autoscrollSpeeds
        func speed(depth: CGFloat) -> CGFloat {
            speeds.lowerBound + (speeds.upperBound - speeds.lowerBound) * min(depth / zone, 1)
        }
        if y < visible.lowerBound + zone { return -speed(depth: visible.lowerBound + zone - y) }
        if y > visible.upperBound - zone { return speed(depth: y - (visible.upperBound - zone)) }
        return 0
    }
}
