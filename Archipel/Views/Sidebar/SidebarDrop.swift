import ArchipelCore
import SwiftUI

extension View {
    /// Folders dragged from Finder become projects of the selected island, and project headers
    /// dragged along the list change the island's order. Anything else is refused, so the drop
    /// never highlights for files or for the app's own tab drags (which travel as plain strings).
    func sidebarDrops(to model: AppModel) -> some View {
        modifier(SidebarDropModifier(model: model))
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

/// What the sidebar's drop targets share: the model, where the sections are, and what each
/// target is showing. Each target keeps its own entry, so one target's drag leaving does not
/// clear what the next one just started showing.
@MainActor @Observable
final class SidebarDropController {
    @ObservationIgnored let model: AppModel
    @ObservationIgnored let layout = ProjectDropLayout()
    private(set) var folderTargets: Set<UUID> = []
    private(set) var slots: [UUID: ProjectDropSlot] = [:]

    init(model: AppModel) {
        self.model = model
    }

    var showsFolderTarget: Bool { !folderTargets.isEmpty }
    var slot: ProjectDropSlot? { slots.values.first }

    /// The island whose projects a header drag can reorder. None while the list spans all of them.
    private var island: Island? {
        model.showsOnlyNeedsMe ? nil : model.selectedIsland
    }

    fileprivate func draggedProject(in session: DropSession) -> Project.ID? {
        island.flatMap { layout.draggedProject(in: session, among: $0.projects) }
    }

    /// The dragged project and where letting go would put it, nil when that changes nothing.
    /// `origin` is the target's top-left in window coordinates, which the session's location is
    /// relative to.
    private func projectDrop(in session: DropSession, origin: CGPoint) -> (id: Project.ID, slot: ProjectDropSlot)? {
        guard let island, let id = draggedProject(in: session),
              let slot = layout.slot(at: session.location.y + origin.y, moving: id, in: island)
        else { return nil }
        return (id, slot)
    }

    fileprivate func update(_ session: DropSession, target: UUID, origin: CGPoint) {
        switch session.phase {
        case .entering, .active:
            if draggedProject(in: session) != nil {
                folderTargets.remove(target)
                let next = projectDrop(in: session, origin: origin)?.slot
                // One tick per slot the line moves to, as in the tab row.
                if let next, next.target != slots[target]?.target { Haptics.alignment() }
                slots[target] = next
            } else {
                folderTargets.insert(target)
            }
        default:
            clear(target)
        }
    }

    fileprivate func drop(_ items: [SidebarDropItem], session: DropSession, target: UUID, origin: CGPoint) {
        let moving = projectDrop(in: session, origin: origin)
        clear(target)
        var folders: [URL] = []
        for item in items {
            switch item {
            case .project(let id):
                if let moving, moving.id == id { model.moveProject(id, before: moving.slot.target) }
            case .url(let url):
                if url.isExistingFolder { folders.append(url) }
            }
        }
        if !folders.isEmpty { model.addProjects(folders: folders) }
    }

    fileprivate func clear(_ target: UUID) {
        folderTargets.remove(target)
        slots[target] = nil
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
    @State private var origin: CGPoint = .zero
    @Environment(\.windowCornerRadius) private var windowRadius

    init(model: AppModel) {
        _controller = State(initialValue: SidebarDropController(model: model))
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
            .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { origin = $0 }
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
            .overlay(alignment: .topLeading) {
                if let slot = controller.slot {
                    Capsule()
                        .fill(.tint)
                        .frame(width: slot.line.width, height: slot.line.height)
                        .offset(x: slot.line.minX - origin.x, y: slot.line.minY - origin.y)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

private extension URL {
    var isExistingFolder: Bool {
        isFileURL && (try? resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }
}
