import ArchipelCore
import SwiftUI
import UISupport

// Dragging a project header up or down the sidebar puts the island's projects in order. The
// picked up project's section fades out, and the others slide apart to leave a gap of its size
// where it would land.
//
// Not `reorderable()`: a List cannot reorder its sections. Put on the section ForEach it hides
// every row and never reports a move (macOS 27.2). So the headers are dragged as plain items, and
// the rest goes by the table the list is built on: the model says how many rows each project has,
// and the table where those rows are, in view or not (see ProjectListRows). The sidebar's drop
// (see SidebarDrop) works out the place from that, and the list's row views are moved out of the
// way behind the list's back (see ProjectRowShifter). Letting go puts the projects in the order
// the rows already showed and takes the rows back to their places in the same turn, so nothing
// jumps.

extension View {
    /// The list side of a project drag: it turns header drags into project drags and tells the
    /// sidebar's drop which table the list is.
    func projectDragSource(island: Island.ID?) -> some View {
        modifier(ProjectDragSource(island: island))
    }

    /// Makes a project header draggable. Outside an island list, as in the "Needs Me" list,
    /// nothing picks the drag up: there is no drag source around it.
    func projectDragHandle(_ project: Project.ID) -> some View {
        draggable(containerItemID: project)
    }
}

/// The project being dragged and where it would land. Rows only watch whether there is one; the
/// sidebar's drop controller keeps the rest current.
@MainActor @Observable
final class ProjectReorderState {
    private(set) var lifted: Project.ID?
    /// Counts up when the list's selection has to be put back to what the workspace says.
    private(set) var selectionEpoch = 0
    /// True during a drag and for a moment after it. The list still holds the press the drag
    /// began with, and ends it as a click when the drag is over: on whatever row is there by
    /// then, which after scrolling is some other project's worktree.
    @ObservationIgnored private(set) var holdsSelection = false
    @ObservationIgnored private var holds = 0
    @ObservationIgnored private(set) var current: ProjectReorder?
    /// The island's projects as they were when the drag began, which `current` counts in.
    @ObservationIgnored private(set) var order: [Project.ID] = []

    func lift(_ reorder: ProjectReorder, order: [Project.ID]) {
        holds += 1
        holdsSelection = true
        current = reorder
        self.order = order
        lifted = reorder.project
    }

    func move(to position: Int) {
        current?.position = position
    }

    func resize(to gap: CGFloat) {
        current?.gap = gap
    }

    func release() {
        guard lifted != nil else { return }
        current = nil
        order = []
        lifted = nil
        let hold = holds
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.holds == hold else { return }
            self.holdsSelection = false
            self.selectionEpoch += 1
        }
    }
}

/// An island's list as the rows of the table it is built on, grouped by project. The table knows
/// where every row is, scrolled into view or not, so a section is always somewhere, however tall
/// it is and however far off it has scrolled.
@MainActor
struct ProjectListRows {
    let table: NSTableView
    /// Each project's first row, and after them the number of rows.
    private let starts: [Int]
    /// Each project's section as it was laid out when these rows were taken, from the top of its
    /// header to where the next one starts. The list gives a section's last row the room below the
    /// section, so that room counts to the section. Kept rather than asked for, so that rows taken
    /// earlier still say something sensible once the table has changed.
    let sections: [Range<CGFloat>]

    /// `counts` is how many rows each of the island's projects has, in their order. Nil when that
    /// does not add up to the table's rows: then the table is not built the way this takes it to
    /// be, or not yet, as while a section folds.
    init?(table: NSTableView, counts: [Int]) {
        let starts = counts.reduce(into: [0]) { $0.append($0.last! + $1) }
        guard !counts.isEmpty, counts.allSatisfy({ $0 > 0 }), starts.last == table.numberOfRows else { return nil }
        self.table = table
        self.starts = starts
        sections = zip(starts, starts.dropFirst()).map { Self.top(ofRow: $0, in: table)..<Self.top(ofRow: $1, in: table) }
    }

    var projectCount: Int { sections.count }

    func rows(ofProjectAt index: Int) -> Range<Int> {
        starts[index]..<starts[index + 1]
    }

    /// The index of the project whose section `row` is in. Nil for a row the table has gained
    /// since these rows were taken, which belongs to no section they know.
    func project(atRow row: Int) -> Int? {
        guard row >= 0, row < starts[starts.count - 1] else { return nil }
        return starts.lastIndex { $0 <= row }
    }

    /// Where `row` starts, and for the row after the last, where the content ends.
    private static func top(ofRow row: Int, in table: NSTableView) -> CGFloat {
        row < table.numberOfRows ? table.rect(ofRow: row).minY : table.rect(ofRow: row - 1).maxY
    }

    /// From the top of the project's header to where the row after it starts.
    func headerHeight(ofProjectAt index: Int) -> CGFloat {
        Self.top(ofRow: starts[index] + 1, in: table) - sections[index].lowerBound
    }

    /// The sections and what the list shows of them, in the table's coordinates. Nil once the
    /// table has left its scroll view.
    var geometry: ProjectDropGeometry? {
        guard let clip = table.enclosingScrollView?.contentView else { return nil }
        let shown = table.convert(clip.bounds, from: clip)
        return ProjectDropGeometry(sections: sections, visible: shown.minY...shown.maxY)
    }

    /// `y` down from the top of the window, as SwiftUI's global coordinates have it, in the
    /// table's coordinates.
    func y(fromTopOfWindow y: CGFloat) -> CGFloat? {
        guard let content = table.window?.contentView else { return nil }
        return table.convert(NSPoint(x: 0, y: content.frame.height - y), from: nil).y
    }
}

/// Moves the list's row views out of a dragged project's way and hides the rows of the project
/// itself. On the row views and not in SwiftUI: an offset on a row's content is clipped by its
/// cell, and the selection highlight, which the list draws, would stay behind.
///
/// The rows move by their layers' transforms, which the table's own geometry knows nothing about,
/// so everything else keeps working in the places the rows were laid out in.
@MainActor
final class ProjectRowShifter {
    private final class Applied {
        var row: Int
        var shift: CGFloat = 0
        var isHidden = false
        init(row: Int) { self.row = row }
    }

    private weak var table: NSTableView?
    private var applied = NSMapTable<NSTableRowView, Applied>.weakToStrongObjects()

    private static let animationKey = "projectReorder.shift"

    private var animates: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    func begin(in table: NSTableView) {
        end(settling: false)
        self.table = table
        // What is there now is in its place and moves from it; what comes later takes the place
        // it should have at once.
        table.enumerateAvailableRowViews { view, row in applied.setObject(Applied(row: row), forKey: view) }
    }

    /// Shows `reorder` on the rows there are. Meant to be called on every frame of the drag:
    /// AppKit may put a transform back when it lays a row out, and scrolling brings in rows that
    /// have not been moved yet, neither of which anything reports.
    func show(_ reorder: ProjectReorder, on rows: ProjectListRows) {
        guard let table, table === rows.table else { return }
        table.enumerateAvailableRowViews { view, row in
            let project = rows.project(atRow: row)
            let shift = project.map(reorder.shift(ofProjectAt:)) ?? 0
            let isHidden = project == reorder.origin
            let known = applied.object(forKey: view)
            let entry = known?.row == row ? known! : Applied(row: row)
            // Only a row that was already showing slides or fades. One that scrolled into view,
            // or a view reused for another row, starts out where it belongs.
            let isShowing = known?.row == row
            set(shift: shift, isHidden: isHidden, on: view, entry: entry, animated: isShowing && animates)
            applied.setObject(entry, forKey: view)
        }
    }

    /// Puts every row back. After a drop that changed the order that happens at once, without an
    /// animation: the list is about to put the rows where they were just shown, and hands the
    /// views out anew while doing so, so none of them may be left half faded either.
    func end(settling: Bool) {
        for view in applied.keyEnumerator().allObjects.compactMap({ $0 as? NSTableRowView }) {
            guard let entry = applied.object(forKey: view) else { continue }
            set(shift: 0, isHidden: false, on: view, entry: entry, animated: animates && !settling)
        }
        applied.removeAllObjects()
        table = nil
    }

    private func set(shift: CGFloat, isHidden: Bool, on view: NSTableRowView, entry: Applied, animated: Bool) {
        if let layer = view.layer {
            let current = layer.affineTransform().ty
            if entry.shift != shift, animated {
                // From where the row is shown right now, which may be in the middle of its last move.
                let from = layer.presentation()?.transform ?? layer.transform
                layer.setAffineTransform(CGAffineTransform(translationX: 0, y: shift))
                let slide = CASpringAnimation(perceptualDuration: Motion.makeRoom.duration, bounce: Motion.makeRoom.bounce)
                slide.keyPath = "transform"
                slide.fromValue = from
                slide.toValue = layer.transform
                layer.add(slide, forKey: Self.animationKey)
            } else if abs(current - shift) > 0.01 {
                // Without an animation, or AppKit took the transform away while laying the row out.
                if entry.shift != shift { layer.removeAnimation(forKey: Self.animationKey) }
                layer.setAffineTransform(CGAffineTransform(translationX: 0, y: shift))
            }
            entry.shift = shift
        }
        let alpha: CGFloat = isHidden ? 0 : 1
        if entry.isHidden != isHidden, animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Motion.hoverDuration
                view.animator().alphaValue = alpha
            }
        } else if entry.isHidden != isHidden || (!animated && view.alphaValue != alpha) {
            view.alphaValue = alpha
        }
        entry.isHidden = isHidden
    }
}

/// Sees a dropped project into its place. The rows were shown making room by transforms the list
/// knows nothing about, so when the list takes the new order, where it scrolls to is its own
/// business: at the end of its content it comes out somewhere else, and the project that was just
/// dropped is out of view. This works out beforehand where the project's header was shown to land,
/// puts it exactly there once the list has caught up, and lets it fade in.
@MainActor
final class ProjectLanding {
    private let table: NSTableView
    private let clip: NSClipView
    /// The top of the gap, below the top of what the list shows.
    private let gapTop: CGFloat
    private let rowHeights: [CGFloat]
    private let headerRow: Int
    private let sectionRows: Int
    private var isSettled = false

    /// `rows` is the list as it is right now, the dragged project folded.
    init?(rows: ProjectListRows, reorder: ProjectReorder, unfoldedRows: Int) {
        let table = rows.table
        let others = (0..<rows.projectCount).filter { $0 != reorder.origin }
        guard let clip = table.enclosingScrollView?.contentView, reorder.origin < rows.projectCount,
              reorder.position <= others.count
        else { return nil }
        let gapTopInList: CGFloat
        if reorder.position < others.count {
            // Moving down, the project it lands before has not moved and the gap is above it.
            // Moving up, that project has moved down by the gap, which is where it was.
            let top = rows.sections[others[reorder.position]].lowerBound
            gapTopInList = reorder.position > reorder.origin ? top - reorder.gap : top
        } else {
            gapTopInList = (rows.sections.last?.upperBound ?? 0) - reorder.gap
        }
        self.table = table
        self.clip = clip
        gapTop = gapTopInList - clip.bounds.minY
        rowHeights = Self.rowHeights(of: table)
        headerRow = others[..<reorder.position].reduce(0) { $0 + rows.rows(ofProjectAt: $1).count }
        sectionRows = unfoldedRows
    }

    private static func rowHeights(of table: NSTableView) -> [CGFloat] {
        (0..<table.numberOfRows).map { table.rect(ofRow: $0).height.rounded() }
    }

    /// Call right after the order changed, and once more a turn later: the first call only does
    /// something if the list could be made to take the new order there and then, which spares
    /// a frame of the list in the wrong place.
    func settle(isLate: Bool) {
        guard !isSettled else { return }
        table.window?.contentView?.layoutSubtreeIfNeeded()
        // Headers and rows differ in height, so a project that changed place shows in the
        // heights. The same heights as before mean the list has not caught up yet.
        if !isLate, rowHeights == Self.rowHeights(of: table) { return }
        guard headerRow < table.numberOfRows else { return }
        isSettled = true
        var bounds = clip.bounds
        bounds.origin.y = table.rect(ofRow: headerRow).minY - gapTop
        scroll(to: clip.constrainBoundsRect(bounds).origin, animated: false)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let header = table.rowView(atRow: headerRow, makeIfNecessary: false)
        else { return }
        header.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.disclosureDuration
            header.animator().alphaValue = 1
        }
    }

    /// Once the project has opened up again: scrolls just far enough to show all of it, or as
    /// much as fits below its header.
    func reveal() {
        table.window?.contentView?.layoutSubtreeIfNeeded()
        let last = min(headerRow + sectionRows, table.numberOfRows) - 1
        guard isSettled, last >= headerRow else { return }
        let top = table.rect(ofRow: headerRow).minY, bottom = table.rect(ofRow: last).maxY
        guard bottom > clip.bounds.maxY else { return }
        var bounds = clip.bounds
        bounds.origin.y = min(top, bottom - bounds.height)
        scroll(to: clip.constrainBoundsRect(bounds).origin, animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func scroll(to origin: NSPoint, animated: Bool) {
        let clip = clip
        guard abs(origin.y - clip.bounds.minY) > 0.5, let scrollView = table.enclosingScrollView else { return }
        guard animated else {
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.revealScrollDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            clip.animator().setBoundsOrigin(origin)
        } completionHandler: {
            MainActor.assumeIsolated { scrollView.reflectScrolledClipView(clip) }
        }
    }
}

/// Keeps the list from picking a row by itself when a drag ends. The list still holds the press
/// the drag began with and ends it as a click once it gets a mouse-up: on whatever row is there
/// by then, which after scrolling is some other project's worktree. The sidebar ignores what the
/// list reports meanwhile (see ProjectReorderState), and this takes the highlight back off before
/// it is ever drawn.
@MainActor
final class ListSelectionGuard {
    private var observer: (any NSObjectProtocol)?
    var isArmed: Bool { observer != nil }

    func arm(_ table: NSTableView) {
        disarm()
        let rows = table.selectedRowIndexes
        observer = NotificationCenter.default.addObserver(
            forName: NSTableView.selectionDidChangeNotification, object: table, queue: nil
        ) { [weak table] _ in
            MainActor.assumeIsolated {
                guard let table, table.selectedRowIndexes != rows else { return }
                table.selectRowIndexes(rows, byExtendingSelection: false)
            }
        }
    }

    func disarm() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }
}

/// A view behind an island's list, there to reach the window the list is in and the table
/// SwiftUI made for it.
@MainActor
final class ProjectListAnchor {
    fileprivate weak var view: NSView?
    private weak var found: NSScrollView?

    var window: NSWindow? { view?.window }

    /// The list is not below the anchor but next to it, somewhere under one of the views around
    /// both. The closest one that holds a list is the one that holds this list: every page of the
    /// pager is a hosting view of its own. The "Needs Me" list has none and shares its view with the
    /// pager under it, so the views in front of the anchor are searched first.
    private var scrollView: NSScrollView? {
        if let found, found.window != nil { return found }
        var branch = view
        while let current = branch, let parent = current.superview {
            let siblings = parent.subviews
            let index = siblings.firstIndex(of: current) ?? 0
            for sibling in siblings[index...] + siblings[..<index] {
                guard let list = Self.list(in: sibling) else { continue }
                found = list
                return list
            }
            branch = parent
        }
        return nil
    }

    private static func list(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.documentView is NSTableView { return scroll }
        for subview in view.subviews {
            if let found = list(in: subview) { return found }
        }
        return nil
    }

    var table: NSTableView? { scrollView?.documentView as? NSTableView }
}

struct ProjectListAnchorView: NSViewRepresentable {
    let anchor: ProjectListAnchor

    func makeNSView(context: Context) -> NSView {
        let view = Passthrough()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    private final class Passthrough: NSView {
        // It sits behind the list and must never take a click.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Scrolls a list while a drag is held near its top or bottom, the way a table does for drags it
/// takes itself. SwiftUI's drop destinations do not.
@MainActor
struct DragAutoscroller {
    private var enteredZone: TimeInterval?
    private var lastStep: TimeInterval = 0

    /// A drag picked up next to an edge, or passing one on its way out, should not send the list
    /// off before the pointer has stayed there.
    private static let delay: TimeInterval = 0.25

    /// Scrolls by one frame's worth at `speed`, in points per second, negative towards the top.
    /// Zero means the pointer is away from the edges.
    mutating func step(_ scrollView: NSScrollView?, speed: CGFloat, at now: TimeInterval) {
        defer { lastStep = now }
        guard let scrollView, speed != 0 else {
            enteredZone = nil
            return
        }
        guard let enteredZone else {
            enteredZone = now
            return
        }
        guard now - enteredZone >= Self.delay else { return }
        let clip = scrollView.contentView
        // A hitch must not turn into a jump.
        let distance = speed * min(now - lastStep, 0.05)
        var bounds = clip.bounds
        bounds.origin.y += clip.isFlipped ? distance : -distance
        // Keeps the list inside its content, insets included.
        let target = clip.constrainBoundsRect(bounds).origin
        if abs(target.y - clip.bounds.origin.y) > 0.01 {
            clip.scroll(to: target)
            scrollView.reflectScrolledClipView(clip)
        }
    }
}

/// Calls back once per frame of the display a view is on, with the frame's time. A display link
/// rather than a timer, so that a drag keeps pace with displays faster than 60 Hz.
@MainActor
final class DragFrameClock {
    private var link: CADisplayLink?
    private var onFrame: (TimeInterval) -> Void = { _ in }

    func start(on view: NSView, onFrame: @escaping (TimeInterval) -> Void) {
        stop()
        self.onFrame = onFrame
        let link = view.displayLink(target: Target(clock: self), selector: #selector(Target.frame(_:)))
        // A drag may keep the run loop in its event tracking mode.
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        onFrame = { _ in }
    }

    /// The link holds its target strongly, and the target holds the clock weakly: a clock that is
    /// let go of stops its link instead of being kept alive by it.
    private final class Target: NSObject {
        weak var clock: DragFrameClock?

        init(clock: DragFrameClock) {
            self.clock = clock
        }

        @objc func frame(_ link: CADisplayLink) {
            guard let clock else { return link.invalidate() }
            clock.onFrame(link.timestamp)
        }
    }
}

extension EnvironmentValues {
    @Entry var projectReorder: ProjectReorderState?
}

private struct ProjectDragSource: ViewModifier {
    let island: Island.ID?
    @Environment(\.sidebarDropController) private var controller
    @State private var anchor = ProjectListAnchor()

    func body(content: Content) -> some View {
        content
            .background { ProjectListAnchorView(anchor: anchor) }
            .onAppear { if let island { controller?.addList(anchor, of: island) } }
            .onChange(of: island) { old, new in
                if let old { controller?.removeList(anchor, of: old) }
                if let new { controller?.addList(anchor, of: new) }
            }
            .onDisappear { if let island { controller?.removeList(anchor, of: island) } }
            .dragContainer(for: ProjectDragItem.self) { ids -> [ProjectDragItem] in
                guard let controller, let island else { return [] }
                return controller.draggableProjects(ids, in: island).map(ProjectDragItem.init)
            }
            .onDragSessionUpdated { session in
                switch session.phase {
                case .initial, .active:
                    if let id = session.draggedItemIDs(for: Project.ID.self).first { controller?.lift(id) }
                case .ended(let operation):
                    finishPress()
                    controller?.dragEnded(dropped: operation != .cancel && operation != .forbidden)
                default:
                    break
                }
            }
    }

    /// The drag session takes the mouse-up that ends the press on the header. Without it the
    /// list's rows stay in that press, and no header drag starts again until something outside
    /// the list is clicked. Handing the list's window a mouse-up of its own ends it. That window
    /// need not be the key one: a drag can end over another window, or another app.
    private func finishPress() {
        guard let window = anchor.window,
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
