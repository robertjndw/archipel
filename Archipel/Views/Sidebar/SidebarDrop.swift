import ArchipelCore
import GitKit
import SwiftUI
import UISupport

extension View {
    /// Folders dragged from Finder become projects of the selected island, project headers dragged
    /// along the list change the island's order, and one dragged over from a window on another island
    /// moves to this one. Anything else is refused, so the drop never highlights for files or for the
    /// app's own tab drags (which travel as plain strings).
    func sidebarDrops(to model: AppModel, window: WindowModel, reorder: ProjectReorderState) -> some View {
        modifier(SidebarDropModifier(model: model, window: window, reorder: reorder))
    }

    /// The same drop for a part of the sidebar that has to take its drags itself. The island
    /// lists do: a drag that starts in a list stays with the list while it is over it, and a
    /// destination around the list never sees it.
    func sidebarDropTarget() -> some View {
        modifier(SidebarDropTarget())
    }
}

/// What the sidebar takes. One type for both, so the list's destination can take folders too:
/// with a destination of its own for projects only, folders dropped on it would be lost.
private enum SidebarDropItem: Transferable {
    case project(Project.ID)
    case url(URL)

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(importing: { (item: ProjectDragItem) in SidebarDropItem.project(item.id) })
        ProxyRepresentation(importing: { (url: URL) in SidebarDropItem.url(url) })
    }
}

/// What the sidebar's drop targets share: the model, the island lists, and the header drag over
/// them. That drag belongs to the target it was last over, so the target it just left does not
/// undo what the next one started showing.
@MainActor @Observable
final class SidebarDropController {
    @ObservationIgnored let model: AppModel
    /// The window the sidebar is in. Weak, as a view of the window keeps this.
    @ObservationIgnored weak var window: WindowModel?
    @ObservationIgnored let reorder: ProjectReorderState
    @ObservationIgnored private var lists: [Island.ID: ProjectListAnchor] = [:]
    @ObservationIgnored private var autoscroller = DragAutoscroller()
    @ObservationIgnored private let clock = DragFrameClock()
    @ObservationIgnored private let shifter = ProjectRowShifter()
    @ObservationIgnored private let selectionGuard = ListSelectionGuard()
    /// The target the drag is over, and the pointer's height in the window, from its top.
    @ObservationIgnored private var pointer: (target: UUID, y: CGFloat)?
    /// The list's rows as they last added up to the island's projects.
    @ObservationIgnored private var rows: ProjectListRows?
    /// Counts the drags, to tell the one a late clean-up was meant for from the next.
    @ObservationIgnored private var lifts = 0
    /// True once the drag was let go: the list stops scrolling, and the place the project was shown
    /// to land then stands until the drop arrives or the drag is over.
    @ObservationIgnored private var isLetGo = false
    private(set) var folderTargets: Set<UUID> = []

    init(model: AppModel, window: WindowModel, reorder: ProjectReorderState) {
        self.model = model
        self.window = window
        self.reorder = reorder
    }

    var showsFolderTarget: Bool { !folderTargets.isEmpty }

    /// The island whose projects a header drag can reorder. None while the list spans all of them.
    private var island: Island? {
        guard let window, !window.showsOnlyNeedsMe else { return nil }
        return window.selectedIsland
    }

    /// The project a drag over the sidebar carries, if it is one of the island's. Worktree IDs are
    /// UUIDs too, so the membership check matters.
    fileprivate func draggedProject(in session: DropSession) -> Project.ID? {
        guard let island, let id = session.localSession?.draggedItemIDs(for: Project.ID.self).first else { return nil }
        return island.projects.contains { $0.id == id } ? id : nil
    }

    /// The island a project dragged here would move to: the one shown, when the project is of another.
    private func destination(of project: Project.ID) -> Island? {
        guard let island, let home = model.workspace.island(containingProject: project), home.id != island.id else { return nil }
        return island
    }

    /// Whether the drag carries a project there is no place for here, as in the "Needs Me" list.
    private func refuses(_ session: DropSession) -> Bool {
        guard let id = session.localSession?.draggedItemIDs(for: Project.ID.self).first, model.workspace.project(id: id) != nil else { return false }
        return draggedProject(in: session) == nil && destination(of: id) == nil
    }

    /// A project changes place rather than being copied anywhere.
    fileprivate func operation(for session: DropSession) -> DropOperation {
        if refuses(session) { return .forbidden }
        let id = session.localSession?.draggedItemIDs(for: Project.ID.self).first
        return id.flatMap(model.workspace.project(id:)) != nil ? .move : .copy
    }

    // MARK: The lists

    func addList(_ anchor: ProjectListAnchor, of island: Island.ID) {
        lists[island] = anchor
    }

    /// A page of the pager may show up for an island before the one it replaces goes away.
    func removeList(_ anchor: ProjectListAnchor, of island: Island.ID) {
        if lists[island] === anchor { lists[island] = nil }
    }

    /// The island's list by its rows, the lifted project folded. Nil while that does not add up.
    private func rows(of island: Island) -> ProjectListRows? {
        guard let table = lists[island.id]?.table else { return nil }
        return ProjectListRows(table: table, counts: island.projects.map { $0.id == reorder.lifted ? 1 : rowCount(of: $0) })
    }

    /// The rows the list has for a project's section, header included.
    private func rowCount(of project: Project) -> Int {
        guard project.isExpanded else { return 1 }
        return 1 + project.worktrees.count + (model.suggestedWorktrees(for: project).isEmpty ? 0 : 1)
    }

    /// Which of `ids` can be dragged: only the island's headers, and only while there is an order to
    /// change or a window on another island to drag one to. The list's selection would otherwise let
    /// a worktree row be dragged too. None while the list is not the table this takes it to be, since
    /// such a drag could neither show where it lands nor put the project there.
    func draggableProjects(_ ids: [Project.ID], in islandID: Island.ID) -> [Project.ID] {
        guard let island, island.id == islandID, rows(of: island) != nil,
              island.projects.count > 1 || model.workspace.windows.contains(where: { $0.selectedIslandID != islandID })
        else { return [] }
        return ids.filter { id in island.projects.contains { $0.id == id } }
    }

    // MARK: The drag itself

    /// A header drag began: its project leaves its place and folds to its header (see the
    /// sidebar's expansion binding), so one header's height is the room the others make for it.
    func lift(_ id: Project.ID) {
        guard reorder.lifted == nil, let island, let index = island.projects.firstIndex(where: { $0.id == id }),
              let rows = rows(of: island)
        else { return }
        lifts += 1
        isLetGo = false
        self.rows = rows
        let lifted = ProjectReorder(project: id, origin: index, gap: rows.headerHeight(ofProjectAt: index))
        withAnimation(foldAnimation) { reorder.lift(lifted, order: island.projects.map(\.id)) }
        shifter.begin(in: rows.table)
        clock.start(on: rows.table) { [weak self] now in self?.follow(frame: now) }
        // Once the project has folded and the rows are where they stay for the rest of the drag:
        // the list picks its row at the mouse-up, before anything here hears the drag is over.
        let lift = lifts, table = rows.table
        DispatchQueue.main.asyncAfter(deadline: .now() + Motion.disclosureDuration) { [weak self] in
            guard let self, self.lifts == lift, self.reorder.lifted != nil else { return }
            self.selectionGuard.arm(table)
        }
    }

    /// Brings the drag up to date: whenever the pointer moves, and on every frame while the drag
    /// lasts, since the list scrolls under a pointer that may not move and the rows need looking
    /// after (see ProjectRowShifter). `now` is the frame's time.
    private func follow(frame now: TimeInterval? = nil) {
        guard let current = reorder.current else { return }
        // Counted in the order the drag began with. Should that have changed under it, by a sync
        // or an undo, the drag has nothing to go by any more.
        guard let island, island.projects.map(\.id) == reorder.order else { return endDrag() }
        // While the project folds the rows may not add up. Until they do, the place and the rows
        // stay as they were last shown: rows taken before can no longer tell which row is whose.
        let fresh = rows(of: island).flatMap { $0.table === rows?.table ? $0 : nil }
        if let fresh {
            rows = fresh
            // The list gives a section's last row the room below the section, and the header only
            // becomes that row once its project has folded, so the height is taken again.
            let section = fresh.sections[current.origin]
            reorder.resize(to: section.upperBound - section.lowerBound)
        }
        guard let rows else { return }
        if let now, !isLetGo {
            let speed = pointerY(in: rows).flatMap { y in rows.geometry?.autoscrollSpeed(at: y) } ?? 0
            autoscroller.step(rows.table.enclosingScrollView, speed: speed, at: now)
        }
        guard let fresh else { return }
        if !isLetGo {
            // Away from the list the project would land where it came from.
            let position = pointerY(in: fresh).flatMap { y in fresh.geometry?.position(at: y, of: current) } ?? current.origin
            if position != current.position {
                // One tick per place the gap moves to, as in the tab row.
                Haptics.alignment()
                reorder.move(to: position)
            }
        }
        if let current = reorder.current { shifter.show(current, on: fresh) }
    }

    private func pointerY(in rows: ProjectListRows) -> CGFloat? {
        pointer.flatMap { rows.y(fromTopOfWindow: $0.y) }
    }

    /// The drag is over. Called off, its project comes back in a moment. Dropped, the project stays
    /// lifted: the drop's items are loaded first, and the drop on the sidebar that puts the
    /// project in its place only comes after that. Should that drop never come, the project
    /// comes back after a moment, unless another drag has begun by then.
    func dragEnded(dropped: Bool) {
        // A drag too short for the guard to have been put up yet.
        if !selectionGuard.isArmed, let table = rows?.table { selectionGuard.arm(table) }
        isLetGo = true
        let lift = lifts
        // Called off, the project comes back as soon as the list has had the mouse-up that the
        // drag source posts for it, which takes a turn or two.
        DispatchQueue.main.asyncAfter(deadline: .now() + (dropped ? 1.5 : 0.05)) { [weak self] in
            if self?.lifts == lift { self?.endDrag() }
        }
    }

    private func endDrag() {
        pointer = nil
        rows = nil
        clock.stop()
        selectionGuard.disarm()
        shifter.end(settling: false)
        withAnimation(foldAnimation) { reorder.release() }
    }

    /// For the dragged project folding to its header and opening up again.
    private var foldAnimation: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : Motion.disclosure
    }

    // MARK: Over a drop target

    /// `origin` is the target's top-left in window coordinates, which the session's location is
    /// relative to.
    fileprivate func update(_ session: DropSession, target: UUID, origin: CGPoint) {
        switch session.phase {
        case .entering, .active:
            if let project = draggedProject(in: session) {
                folderTargets.remove(target)
                lift(project)
                pointer = (target, session.location.y + origin.y)
                follow()
            } else if !refuses(session) {
                folderTargets.insert(target)
            }
        case .exiting, .ended(.cancel), .ended(.forbidden):
            clear(target)
        default:
            // Let go over the target, which is reported in several steps before the drop itself
            // arrives with the loaded items. The project stays where it is shown until then;
            // going back first would show as a wobble, or drop it where it came from.
            folderTargets.remove(target)
            if pointer?.target == target { isLetGo = true }
        }
    }

    fileprivate func drop(_ items: [SidebarDropItem], session: DropSession, target: UUID, origin: CGPoint) {
        folderTargets.remove(target)
        // The project lands where it was last shown to land, not where the session says the
        // pointer is by the time the items have loaded.
        let landing = reorder.current
        isLetGo = true
        var landed = false
        var folders: [URL] = []
        for item in items {
            switch item {
            case .project(let id):
                if let island = destination(of: id) {
                    model.moveProject(id, to: island.id, in: window?.id)
                    continue
                }
                guard let landing, landing.project == id, landing.changesOrder, let island else { continue }
                landed = true
                // In one turn with the move, so the rows are back in their places as the list
                // puts them where they were just shown. The project is still folded then, as it
                // was shown, and opens up a turn later, where that can be animated by itself.
                let arrival = rows(of: island).flatMap {
                    ProjectLanding(rows: $0, reorder: landing, unfoldedRows: rowCount(of: island.projects[landing.origin]))
                }
                // The order is about to change, which a frame in between would take for a sync.
                clock.stop()
                selectionGuard.disarm()
                shifter.end(settling: true)
                model.moveProject(id, before: landing.target(among: island.projects))
                arrival?.settle(isLate: false)
                let lift = lifts
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.lifts == lift else { return }
                    arrival?.settle(isLate: true)
                    self.endDrag()
                    // The project opens up in the turn after that one.
                    DispatchQueue.main.async { arrival?.reveal() }
                }
            case .url(let url):
                if url.isExistingFolder { folders.append(url) }
            }
        }
        // Back where it came from, or a drop that brought no project to put anywhere: nothing
        // is left to wait for.
        if landing != nil, !landed { endDrag() }
        guard let window else { return }
        // A drop from outside does not make the window key, but it is where the user is working.
        model.setActiveWindow(window.id)
        if !folders.isEmpty {
            model.addProjects(folders: folders, in: window.id)
        } else if let address = remoteRepositoryAddress(in: items) {
            window.cloneRepository(prefill: address)
        }
    }

    /// A link dragged from a browser, when it is the only thing dropped and names a repository.
    /// Several links, or links mixed with folders, are more likely a mistake than a request.
    private func remoteRepositoryAddress(in items: [SidebarDropItem]) -> String? {
        let links = items.compactMap { item -> URL? in
            if case .url(let url) = item, !url.isFileURL { url } else { nil }
        }
        guard links.count == 1, let link = links.first, items.count == 1 else { return nil }
        return CloneSource(typed: link.absoluteString) == nil ? nil : link.absoluteString
    }

    fileprivate func clear(_ target: UUID) {
        folderTargets.remove(target)
        // Whatever a target reports after the drag was let go, the place it had then stands.
        guard pointer?.target == target, !isLetGo else { return }
        pointer = nil
        follow()
    }
}

extension EnvironmentValues {
    @Entry var sidebarDropController: SidebarDropController?
}

private struct SidebarDropTarget: ViewModifier {
    @Environment(\.sidebarDropController) private var controller
    @State private var id = UUID()
    @State private var origin: CGPoint = .zero

    func body(content: Content) -> some View {
        if let controller {
            content
                .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { origin = $0 }
                .dropDestination(for: SidebarDropItem.self) { items, session in
                    controller.drop(items, session: session, target: id, origin: origin)
                }
                .dropConfiguration { DropConfiguration(operation: controller.operation(for: $0)) }
                .onDropSessionUpdated { session in
                    controller.update(session, target: id, origin: origin)
                }
                .onDisappear { controller.clear(id) }
        } else {
            content
        }
    }
}

private struct SidebarDropModifier: ViewModifier {
    @State private var controller: SidebarDropController
    @Environment(\.windowCornerRadius) private var windowRadius
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel, window: WindowModel, reorder: ProjectReorderState) {
        _controller = State(initialValue: SidebarDropController(model: model, window: window, reorder: reorder))
    }

    private static let inset: CGFloat = 4

    /// The outline's leading corners sit in the window's corners and nest in them; the trailing
    /// ones face the content and take the plain control radius. The sidebar starts below the top
    /// line's inset, which puts the top corner that much further from the window's.
    private var outline: UnevenRoundedRectangle {
        let top = Self.inset + WindowButtons.topInset(for: controller.model.settings.paneStyle)
        return UnevenRoundedRectangle(
            topLeadingRadius: Chrome.concentricRadius(windowRadius, inset: top),
            bottomLeadingRadius: windowRadius - Self.inset,
            bottomTrailingRadius: Chrome.controlRadius,
            topTrailingRadius: Chrome.controlRadius,
            style: .continuous
        )
    }

    func body(content: Content) -> some View {
        content
            .sidebarDropTarget()
            .environment(\.sidebarDropController, controller)
            .environment(\.projectReorder, controller.reorder)
            .overlay {
                if controller.showsFolderTarget {
                    outline
                        .fill(.tint.opacity(0.12))
                        .strokeBorder(.tint, lineWidth: 1.5)
                        .padding(Self.inset)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : Motion.hover, value: controller.showsFolderTarget)
    }
}

private extension URL {
    var isExistingFolder: Bool {
        isFileURL && (try? resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }
}
