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

/// Where one island's list and its sections were last laid out, all in one coordinate space with
/// y growing downwards, and what a project dragged over them would do.
public struct ProjectDropGeometry: Sendable {
    public var list: CGRect
    public var headers: [Project.ID: CGRect]
    /// The rows of each project's section, by worktree ID, or by the project's ID for a row that
    /// belongs to no worktree.
    public var rows: [Project.ID: [UUID: CGRect]]

    public init(list: CGRect, headers: [Project.ID: CGRect], rows: [Project.ID: [UUID: CGRect]] = [:]) {
        self.list = list
        self.headers = headers
        self.rows = rows
    }

    /// The place among the others a project dragged to `y` would take: after every section whose
    /// middle, where it is shown right now, is above `y`. Going by what is shown is what keeps it
    /// steady: a section that made room has moved past the pointer by the dragged one's height, so
    /// the pointer has to come all the way back over its middle to undo that. Nil outside the list,
    /// or with none of the island's headers in view.
    public func position(at y: CGFloat, of reorder: ProjectReorder, among projects: [Project]) -> Int? {
        guard projects.indices.contains(reorder.origin), (list.minY...list.maxY).contains(y) else { return nil }
        // Only the sections in view have frames to go by, one unbroken run of them; those before
        // it are further up and those after it further down than any of them.
        let inView = projects.indices.filter { header(of: projects[$0]) != nil }
        guard let first = inView.first else { return nil }
        let others = projects.indices.filter { $0 != reorder.origin }
        let place = others.firstIndex { index in
            guard let middle = middle(ofSectionAt: index, among: projects) else { return index > first }
            return middle + reorder.shift(ofProjectAt: index) >= y
        }
        return place ?? others.count
    }

    /// The headers in view, by their project's index among `projects`.
    public func headersInView(among projects: [Project]) -> [(index: Int, frame: CGRect)] {
        projects.indices.compactMap { index in header(of: projects[index]).map { (index, $0) } }
    }

    private func middle(ofSectionAt index: Int, among projects: [Project]) -> CGFloat? {
        guard let top = header(of: projects[index]), var bottom = bottom(of: projects[index]) else { return nil }
        if projects.indices.contains(index + 1) {
            // Up to the next header where there is one. Without it in view the section runs on
            // past the list's end, however few of its rows have frames.
            bottom = header(of: projects[index + 1])?.minY ?? max(bottom, list.maxY)
        }
        return (top.minY + bottom) / 2
    }

    /// A header's frame while any of it is in view. A header that scrolled out may have left its
    /// last frame behind, and that frame says nothing about where the header is now.
    private func header(of project: Project) -> CGRect? {
        guard let frame = headers[project.id], frame.maxY > list.minY, frame.minY < list.maxY else { return nil }
        return frame
    }

    /// The bottom of a project's section. Rows of a collapsed section, or of worktrees that are
    /// gone, may have left frames behind, so only the current ones count.
    private func bottom(of project: Project) -> CGFloat? {
        guard let header = headers[project.id] else { return nil }
        guard project.isExpanded, let rows = rows[project.id] else { return header.maxY }
        let current = rows.filter { key, _ in key == project.id || project.worktrees.contains { $0.id == key } }
        return current.values.map(\.maxY).reduce(header.maxY, max)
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
        let zone = min(Self.autoscrollZone, list.height / 2)
        guard zone > 0 else { return 0 }
        let speeds = Self.autoscrollSpeeds
        func speed(depth: CGFloat) -> CGFloat {
            speeds.lowerBound + (speeds.upperBound - speeds.lowerBound) * min(depth / zone, 1)
        }
        if y < list.minY + zone { return -speed(depth: list.minY + zone - y) }
        if y > list.maxY - zone { return speed(depth: y - (list.maxY - zone)) }
        return 0
    }
}
