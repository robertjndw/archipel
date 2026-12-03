import ArchipelCore
import SwiftUI

extension View {
    /// Folders dragged from Finder become projects of the selected island, and project headers
    /// dragged along the list change the island's order. Anything else is refused, so the drop
    /// never highlights for files or for the app's own tab drags (which travel as plain strings).
    func sidebarDrops(to model: AppModel, reorder: ProjectReorderState) -> some View {
        modifier(SidebarDropModifier(model: model, reorder: reorder))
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

/// What the sidebar's drop targets share: the model, where the sections are, and the header drag
/// over them. That drag belongs to the target it was last over, so the target it just left does
/// not undo what the next one started showing.
@MainActor @Observable
final class SidebarDropController {
    @ObservationIgnored let model: AppModel
    @ObservationIgnored let layout = ProjectDropLayout()
    @ObservationIgnored let reorder: ProjectReorderState
    @ObservationIgnored private let autoscroller = DragAutoscroller()
    @ObservationIgnored private let shifter = ProjectRowShifter()
    @ObservationIgnored private let selectionGuard = ListSelectionGuard()
    @ObservationIgnored private var drag: (target: UUID, y: CGFloat)?
    /// Counts the drags, to tell the one a late clean-up was meant for from the next.
    @ObservationIgnored private var lifts = 0
    /// True once the drag was let go over something that took it, until the drop arrives.
    @ObservationIgnored private var awaitsDrop = false
    private(set) var folderTargets: Set<UUID> = []

    init(model: AppModel, reorder: ProjectReorderState) {
        self.model = model
        self.reorder = reorder
    }

    var showsFolderTarget: Bool { !folderTargets.isEmpty }

    /// The island whose projects a header drag can reorder. None while the list spans all of them.
    private var island: Island? {
        model.showsOnlyNeedsMe ? nil : model.selectedIsland
    }

    fileprivate func draggedProject(in session: DropSession) -> Project.ID? {
        island.flatMap { layout.draggedProject(in: session, among: $0.projects) }
    }

    // MARK: The drag itself

    /// A header drag began: its project leaves its place and folds to its header (see the
    /// sidebar's expansion binding), so one header's height is the room the others make for it.
    func lift(_ id: Project.ID) {
        guard reorder.lifted == nil, let island, let index = island.projects.firstIndex(where: { $0.id == id }),
              let gap = layout.headerHeight(of: id, in: island.id), let table = layout.table(of: island.id)
        else { return }
        lifts += 1
        awaitsDrop = false
        let lifted = ProjectReorder(project: id, origin: index, gap: gap)
        withAnimation(foldAnimation) { reorder.lift(lifted, order: island.projects.map(\.id)) }
        shifter.begin(in: table) { [weak self] in
            guard let self, let island = self.island, self.reorder.current != nil else { return nil }
            // The list gives a section's last row the room below the section, and the header only
            // becomes that row once its project has folded, so the height is taken again.
            if let gap = self.layout.headerHeight(of: id, in: island.id) { self.reorder.resize(to: gap) }
            return self.reorder.current.map { ($0, self.layout.headerRows(of: island)) }
        }
        // Once the project has folded and the rows are where they stay for the rest of the drag:
        // the list picks its row at the mouse-up, before anything here hears the drag is over.
        let lift = lifts
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.lifts == lift, self.reorder.lifted != nil else { return }
            self.selectionGuard.arm(table)
        }
    }

    /// The drag is over. Called off, its project comes back in a moment. Dropped, the project stays
    /// lifted: the drop's items are loaded first, and the drop on the sidebar that puts the
    /// project in its place only comes after that. Should that drop never come, the project
    /// comes back after a moment, unless another drag has begun by then.
    func dragEnded(dropped: Bool) {
        autoscroller.stop()
        // A drag too short for the guard to have been put up yet.
        if !selectionGuard.isArmed, let island, let table = layout.table(of: island.id) { selectionGuard.arm(table) }
        awaitsDrop = dropped
        let lift = lifts
        // Called off, the project comes back as soon as the list has had the mouse-up that the
        // drag source posts for it, which takes a turn or two.
        DispatchQueue.main.asyncAfter(deadline: .now() + (dropped ? 1.5 : 0.05)) { [weak self] in
            if self?.lifts == lift { self?.endDrag() }
        }
    }

    private func endDrag() {
        drag = nil
        autoscroller.stop()
        selectionGuard.disarm()
        shifter.end(settling: false)
        withAnimation(foldAnimation) { reorder.release() }
    }

    /// What it takes to see the project into the place it is shown to land in.
    private func arrival(of landing: ProjectReorder, in island: Island) -> ProjectLanding? {
        guard let table = layout.table(of: island.id), island.projects.indices.contains(landing.origin) else { return nil }
        let rows = island.projects.map { $0.id == landing.project ? 1 : rowCount(of: $0) }
        return ProjectLanding(
            table: table, rows: rows, reorder: landing, unfoldedRows: rowCount(of: island.projects[landing.origin])
        )
    }

    /// The rows the list has for a project's section, header included.
    private func rowCount(of project: Project) -> Int {
        guard project.isExpanded else { return 1 }
        return 1 + project.worktrees.count + (model.suggestedWorktrees(for: project).isEmpty ? 0 : 1)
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
                drag = (target, session.location.y + origin.y)
                refreshPosition()
                autoscroll()
            } else {
                folderTargets.insert(target)
            }
        case .exiting, .ended(.cancel), .ended(.forbidden):
            clear(target)
        default:
            // Let go over the target, which is reported in several steps before the drop itself
            // arrives with the loaded items. The project stays where it is shown until then;
            // going back first would show as a wobble, or drop it where it came from.
            folderTargets.remove(target)
            autoscroller.stop()
        }
    }

    /// Where the project would land now. Away from the list it would land where it came from.
    private func refreshPosition() {
        guard let current = reorder.current else { return }
        // Counted in the order the drag began with. Should that have changed under it, by a sync
        // or an undo, the drag has nothing to go by any more.
        guard let island, island.projects.map(\.id) == reorder.order else { return endDrag() }
        let position = drag.flatMap { drag in
            layout.geometry(of: island.id)?.position(at: drag.y, of: current, among: island.projects)
        } ?? current.origin
        guard position != current.position else { return }
        // One tick per place the gap moves to, as in the tab row.
        Haptics.alignment()
        reorder.move(to: position)
        shifter.refresh()
    }

    /// Near the list's top or bottom the list scrolls, and the gap follows what comes into view
    /// under a pointer that may not move at all.
    private func autoscroll() {
        guard let drag, let island, let geometry = layout.geometry(of: island.id) else { return autoscroller.stop() }
        let speed = geometry.autoscrollSpeed(at: drag.y)
        autoscroller.scroll(layout.scrollView(of: island.id), speed: speed) { [weak self] in
            self?.refreshPosition()
        }
    }

    fileprivate func drop(_ items: [SidebarDropItem], session: DropSession, target: UUID, origin: CGPoint) {
        folderTargets.remove(target)
        // The project lands where it was last shown to land, not where the session says the
        // pointer is by the time the items have loaded.
        let landing = reorder.current
        drag = nil
        autoscroller.stop()
        var folders: [URL] = []
        for item in items {
            switch item {
            case .project(let id):
                guard let landing, landing.project == id, landing.changesOrder, let island else { continue }
                // In one turn with the move, so the rows are back in their places as the list
                // puts them where they were just shown. The project is still folded then, as it
                // was shown, and opens up a turn later, where that can be animated by itself.
                let arrival = self.arrival(of: landing, in: island)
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
        if let landing, !landing.changesOrder { endDrag() }
        if !folders.isEmpty { model.addProjects(folders: folders) }
    }

    fileprivate func clear(_ target: UUID) {
        folderTargets.remove(target)
        // Whatever a target reports after the drag was let go, the place it had then stands.
        guard drag?.target == target, !awaitsDrop else { return }
        drag = nil
        autoscroller.stop()
        refreshPosition()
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
                // A project changes place rather than being copied anywhere.
                .dropConfiguration { session in
                    DropConfiguration(operation: controller.draggedProject(in: session) != nil ? .move : .copy)
                }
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

    init(model: AppModel, reorder: ProjectReorderState) {
        _controller = State(initialValue: SidebarDropController(model: model, reorder: reorder))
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
            .environment(\.projectDropLayout, controller.layout)
            .environment(\.projectReorder, controller.reorder)
            .overlay {
                if controller.showsFolderTarget {
                    outline
                        .fill(.tint.opacity(0.08))
                        .strokeBorder(.tint, lineWidth: 2)
                        .padding(Self.inset)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(Motion.hover, value: controller.showsFolderTarget)
    }
}

private extension URL {
    var isExistingFolder: Bool {
        isFileURL && (try? resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }
}
