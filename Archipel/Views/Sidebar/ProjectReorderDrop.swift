import ArchipelCore
import SwiftUI

// Dragging a project header up or down the sidebar puts the island's projects in order, with a
// line where the project will land.
//
// Not `reorderable()`: a List cannot reorder its sections. Put on the section ForEach it hides
// every row and never reports a move (macOS 27.2). So the headers are dragged as plain items, and
// the sidebar's drop (see SidebarDrop) works out the slot from where headers and rows were laid out.

extension View {
    /// The list side of a project drag: it turns header drags into project drags and reports
    /// where the list is.
    func projectDragSource(island: Island.ID?, projects: [Project]) -> some View {
        modifier(ProjectDragSource(island: island, projects: projects))
    }

    /// Makes a project header draggable and reports where it is. Inert outside an island list,
    /// such as the "Needs Me" list, which has no drag source.
    func projectDragHandle(_ project: Project.ID) -> some View {
        draggable(containerItemID: project)
            .modifier(ProjectFrameReporter(project: project, part: .header))
    }

    /// Reports the frame of one of a project's rows (a worktree, or `key` for any other row) so the
    /// line after that project can sit below its last row.
    func projectDropFrame(row key: UUID, in project: Project.ID) -> some View {
        modifier(ProjectFrameReporter(project: project, part: .row(key)))
    }
}

/// Where a project drop would land: before `target`, or last when that is nil. `line` is the
/// insertion line's frame in window coordinates.
struct ProjectDropSlot: Equatable {
    var target: Project.ID?
    var line: CGRect
}

/// Where the lists and their sections were last laid out, in window coordinates. Not observed:
/// the frames change with every scroll and are only read while a drag is over the sidebar. The
/// list's rows live in hosting views of their own, which is why they report here instead of
/// through preferences.
@MainActor
final class ProjectDropLayout {
    fileprivate var lists: [Island.ID: CGRect] = [:]
    fileprivate var headers: [Project.ID: CGRect] = [:]
    fileprivate var rows: [Project.ID: [UUID: CGRect]] = [:]

    /// The project a drag over the sidebar carries, if it is one of `projects`. Worktree IDs are
    /// UUIDs too, so the membership check matters.
    func draggedProject(in session: DropSession, among projects: [Project]) -> Project.ID? {
        guard let id = session.localSession?.draggedItemIDs(for: Project.ID.self).first else { return nil }
        return projects.contains { $0.id == id } ? id : nil
    }

    /// The slot at `y`: before the first project whose header's middle is further down. Over a
    /// project's rows that means after the project. Nil when a drop there would leave the order as
    /// it is, or would land outside the island's list.
    func slot(at y: CGFloat, moving id: Project.ID, in island: Island) -> ProjectDropSlot? {
        let projects = island.projects
        guard let from = projects.firstIndex(where: { $0.id == id }),
              let list = lists[island.id], (list.minY...list.maxY).contains(y)
        else { return nil }
        // Only the headers around what is in view are laid out, one unbroken run of them; those
        // above it are further up and those below further down than any of them.
        let laidOut = projects.indices.filter { headers[projects[$0].id] != nil }
        guard let last = laidOut.last else { return nil }
        let index = laidOut.first { headers[projects[$0].id]!.midY > y } ?? last + 1
        guard index != from, index != from + 1 else { return nil }

        var lineY: CGFloat
        let above = index > 0 ? bottom(of: projects[index - 1]) : nil
        if index < projects.count, let header = headers[projects[index].id] {
            // Halfway between the section above and this header, or just above the first one.
            lineY = above.map { ($0 + header.minY) / 2 } ?? header.minY - Self.lineHeight
        } else {
            // Last, or before a header that is not laid out yet.
            guard let above else { return nil }
            lineY = above + Self.lineHeight
        }
        // Above the first header or below a section that runs out of sight, the line stays at the
        // list's edge rather than vanishing under the bars around it.
        let edge = Self.lineHeight / 2
        lineY = min(max(lineY, list.minY + edge), list.maxY - edge)
        guard let width = projects.lazy.compactMap({ self.headers[$0.id] }).first else { return nil }
        let line = CGRect(x: width.minX, y: lineY - edge, width: width.width, height: Self.lineHeight)
        return ProjectDropSlot(target: index < projects.count ? projects[index].id : nil, line: line)
    }

    static let lineHeight: CGFloat = 2

    /// The bottom of a project's section. Rows of a collapsed section, or of worktrees that are
    /// gone, may have left frames behind, so only the current ones count.
    private func bottom(of project: Project) -> CGFloat? {
        guard let header = headers[project.id] else { return nil }
        guard project.isExpanded, let rows = rows[project.id] else { return header.maxY }
        let current = rows.filter { key, _ in key == project.id || project.worktrees.contains { $0.id == key } }
        return current.values.map(\.maxY).reduce(header.maxY, max)
    }
}

extension EnvironmentValues {
    @Entry var projectDropLayout: ProjectDropLayout?
}

private struct ProjectFrameReporter: ViewModifier {
    enum Part { case header, row(UUID) }

    let project: Project.ID
    let part: Part
    @Environment(\.projectDropLayout) private var layout

    func body(content: Content) -> some View {
        if let layout {
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { store($0, in: layout) }
                .onDisappear { store(nil, in: layout) }
        } else {
            content
        }
    }

    private func store(_ frame: CGRect?, in layout: ProjectDropLayout) {
        switch part {
        case .header: layout.headers[project] = frame
        case .row(let key): layout.rows[project, default: [:]][key] = frame
        }
    }
}

private struct ProjectDragSource: ViewModifier {
    let island: Island.ID?
    let projects: [Project]
    @Environment(\.projectDropLayout) private var layout

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                if let island { layout?.lists[island] = frame }
            }
            // Only this island's headers, and only while there is an order to change. The list's
            // selection would otherwise let a worktree row be dragged too.
            .dragContainer(for: ProjectDragItem.self) { ids -> [ProjectDragItem] in
                guard projects.count > 1 else { return [] }
                return ids.filter { id in projects.contains { $0.id == id } }.map(ProjectDragItem.init)
            }
            .onDragSessionUpdated { session in
                if case .ended = session.phase { finishPress() }
            }
    }

    /// The drag session takes the mouse-up that ends the press on the header. Without it the
    /// list's rows stay in that press, and no header drag starts again until something outside
    /// the list is clicked. Handing the window a mouse-up of its own ends it.
    private func finishPress() {
        guard let window = NSApp.keyWindow,
              let up = NSEvent.mouseEvent(
                  with: .leftMouseUp,
                  location: window.mouseLocationOutsideOfEventStream,
                  modifierFlags: [],
                  timestamp: ProcessInfo.processInfo.systemUptime,
                  windowNumber: window.windowNumber,
                  context: nil,
                  eventNumber: 0,
                  clickCount: 1,
                  pressure: 0
              )
        else { return }
        NSApp.postEvent(up, atStart: false)
    }
}
