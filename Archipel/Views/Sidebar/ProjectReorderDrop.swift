import ArchipelCore
import SwiftUI

// Dragging a project header up or down the sidebar puts the island's projects in order. The
// picked up project's section fades out, and the others slide apart to leave a gap of its size
// where it would land.
//
// Not `reorderable()`: a List cannot reorder its sections. Put on the section ForEach it hides
// every row and never reports a move (macOS 27.2). So the headers are dragged as plain items, the
// sidebar's drop (see SidebarDrop) works out the place from where headers and rows were laid out,
// and the list's row views are moved out of the way behind the list's back (see ProjectRowShifter).
// Letting go puts the projects in the order the rows already showed and takes the rows back to
// their places in the same turn, so nothing jumps.

extension View {
    /// The list side of a project drag: it turns header drags into project drags and reports
    /// where the list is.
    func projectDragSource(island: Island.ID?, projects: [Project]) -> some View {
        modifier(ProjectDragSource(island: island, projects: projects))
    }

    /// Makes a project header draggable and reports where it is. Outside an island list, as in
    /// the "Needs Me" list, nothing picks the drag up: there is no drag source around it.
    func projectDragHandle(_ project: Project.ID) -> some View {
        draggable(containerItemID: project)
            .modifier(ProjectFrameReporter(project: project, part: .header))
    }

    /// Reports the frame of one of a project's rows (a worktree, or `key` for any other row), so
    /// that it is known where the project's section ends.
    func projectDropFrame(row key: UUID, in project: Project.ID) -> some View {
        modifier(ProjectFrameReporter(project: project, part: .row(key)))
    }
}

/// Where the lists and their sections were last laid out, in window coordinates. Not observed:
/// the frames change with every scroll and are only read while a drag is over the sidebar. The
/// list's rows live in hosting views of their own, which is why they report here instead of
/// through preferences.
@MainActor
final class ProjectDropLayout {
    fileprivate var lists: [Island.ID: CGRect] = [:]
    fileprivate var anchors: [Island.ID: ProjectListAnchor] = [:]
    fileprivate var headers: [Project.ID: CGRect] = [:]
    fileprivate var rows: [Project.ID: [UUID: CGRect]] = [:]

    /// The project a drag over the sidebar carries, if it is one of `projects`. Worktree IDs are
    /// UUIDs too, so the membership check matters.
    func draggedProject(in session: DropSession, among projects: [Project]) -> Project.ID? {
        guard let id = session.localSession?.draggedItemIDs(for: Project.ID.self).first else { return nil }
        return projects.contains { $0.id == id } ? id : nil
    }

    /// What the island's list looks like right now, nil before it was laid out.
    func geometry(of island: Island.ID) -> ProjectDropGeometry? {
        lists[island].map { ProjectDropGeometry(list: $0, headers: headers, rows: rows) }
    }

    /// The scroll view behind the island's list.
    func scrollView(of island: Island.ID) -> NSScrollView? {
        anchors[island]?.scrollView
    }

    /// The height of a project's header as the list has it, which is the row's and so includes
    /// the room the list leaves around the header. Nil while the header is out of view.
    func headerHeight(of project: Project.ID, in island: Island.ID) -> CGFloat? {
        guard let header = headers[project], let list = lists[island], header.maxY > list.minY, header.minY < list.maxY
        else { return nil }
        return anchors[island]?.rowHeight(at: header) ?? header.height
    }

    func table(of island: Island.ID) -> NSTableView? {
        anchors[island]?.table
    }

    /// The list's row of each of the island's headers in view, top to bottom.
    func headerRows(of island: Island) -> [(row: Int, project: Int)] {
        guard let geometry = geometry(of: island.id), let anchor = anchors[island.id] else { return [] }
        return geometry.headersInView(among: island.projects).compactMap { header in
            anchor.row(at: header.frame).map { ($0, header.index) }
        }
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

/// Moves the list's row views out of a dragged project's way and hides the rows of the project
/// itself. On the row views and not in SwiftUI: an offset on a row's content is clipped by its
/// cell, and the selection highlight, which the list draws, would stay behind.
///
/// The rows move by their layers' transforms, which the list's own geometry and the frames
/// SwiftUI reports know nothing about, so everything else keeps working in the places the rows
/// were laid out in. AppKit may put a transform back when it lays a row out, and scrolling brings
/// in rows that have not been moved yet, which is why this keeps looking after the rows for as
/// long as the drag lasts.
@MainActor
final class ProjectRowShifter {
    /// What the rows should show: the drag, and the row each header in view is at, in order.
    typealias Source = () -> (reorder: ProjectReorder, headers: [(row: Int, project: Int)])?

    private final class Applied {
        var row: Int
        var shift: CGFloat = 0
        var isHidden = false
        init(row: Int) { self.row = row }
    }

    private weak var table: NSTableView?
    private var source: Source?
    private var applied = NSMapTable<NSTableRowView, Applied>.weakToStrongObjects()
    private var timer: Timer?
    private var scrollObserver: (any NSObjectProtocol)?

    private static let makeRoom: (duration: TimeInterval, bounce: CGFloat) = (0.32, 0.12)
    private static let fade: TimeInterval = 0.16
    private static let animationKey = "projectReorder.shift"

    private var animates: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    func begin(in table: NSTableView, source: @escaping Source) {
        end(settling: false)
        self.table = table
        self.source = source
        // What is there now is in its place and moves from it; what comes later takes the place
        // it should have at once.
        table.enumerateAvailableRowViews { view, row in applied.setObject(Applied(row: row), forKey: view) }
        if let clip = table.enclosingScrollView?.contentView {
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        refresh()
    }

    func refresh() {
        guard let table, let state = source?() else { return }
        table.enumerateAvailableRowViews { view, row in
            // A row belongs to the last header at or above it. Above the first header in view it
            // belongs to the project before that one, whose header has scrolled out.
            let project = state.headers.last { $0.row <= row }?.project ?? state.headers.first.map { $0.project - 1 }
            let shift = project.map(state.reorder.shift(ofProjectAt:)) ?? 0
            let isHidden = project == state.reorder.origin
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
        timer?.invalidate()
        timer = nil
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        scrollObserver = nil
        source = nil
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
                let slide = CASpringAnimation(perceptualDuration: Self.makeRoom.duration, bounce: Self.makeRoom.bounce)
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
                context.duration = Self.fade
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

    /// `rows` is how many rows the list has for each of the island's projects right now, in
    /// their order, the dragged one folded. Nil when that does not add up to the list's rows:
    /// then the list is not built the way this takes it to be, and it is left alone.
    init?(table: NSTableView, rows: [Int], reorder: ProjectReorder, unfoldedRows: Int) {
        guard let clip = table.enclosingScrollView?.contentView, rows.indices.contains(reorder.origin),
              rows.reduce(0, +) == table.numberOfRows, table.numberOfRows > 0
        else { return nil }
        let starts = rows.indices.map { rows[..<$0].reduce(0, +) }
        let others = rows.indices.filter { $0 != reorder.origin }
        guard reorder.position <= others.count else { return nil }
        let gapTopInList: CGFloat
        if reorder.position < others.count {
            // Moving down, the project it lands before has not moved and the gap is above it.
            // Moving up, that project has moved down by the gap, which is where it was.
            let top = table.rect(ofRow: starts[others[reorder.position]]).minY
            gapTopInList = reorder.position > reorder.origin ? top - reorder.gap : top
        } else {
            gapTopInList = table.rect(ofRow: table.numberOfRows - 1).maxY - reorder.gap
        }
        self.table = table
        self.clip = clip
        gapTop = gapTopInList - clip.bounds.minY
        rowHeights = Self.rowHeights(of: table)
        headerRow = others[..<reorder.position].reduce(0) { $0 + rows[$1] }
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
            context.duration = 0.2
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
            context.duration = 0.25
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

/// A view behind an island's list, there to reach the window the list is in and the scroll view
/// SwiftUI made for it.
@MainActor
final class ProjectListAnchor {
    fileprivate weak var view: NSView?
    private weak var found: NSScrollView?

    var window: NSWindow? { view?.window }

    /// The list is not below the anchor but next to it, somewhere under one of the views around
    /// both. The closest one that holds a list is the one that holds this list: every page of the
    /// pager is a hosting view of its own.
    var scrollView: NSScrollView? {
        if let found, found.window != nil { return found }
        var ancestor = view?.superview
        while let current = ancestor {
            if let list = Self.list(in: current) {
                found = list
                return list
            }
            ancestor = current.superview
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

    /// The list's row at `frame`, which is in the window's coordinates as SwiftUI has them, from
    /// the top left.
    func row(at frame: CGRect) -> Int? {
        guard let table, let content = table.window?.contentView else { return nil }
        let inWindow = NSPoint(x: frame.midX, y: content.frame.height - frame.midY)
        let row = table.row(at: table.convert(inWindow, from: nil))
        return row >= 0 ? row : nil
    }

    /// How tall the list's row at `frame` is, up to where the next row starts.
    func rowHeight(at frame: CGRect) -> CGFloat? {
        guard let table, let row = row(at: frame) else { return nil }
        let top = table.rect(ofRow: row).minY
        let next = row + 1
        return (next < table.numberOfRows ? table.rect(ofRow: next).minY : table.rect(ofRow: row).maxY) - top
    }
}

private struct ProjectListAnchorView: NSViewRepresentable {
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
final class DragAutoscroller {
    private var timer: Timer?
    private weak var scrollView: NSScrollView?
    private var speed: CGFloat = 0
    private var enteredZone: TimeInterval = 0
    private var lastTick: TimeInterval = 0
    private var onTick: () -> Void = {}

    /// A drag picked up next to an edge, or passing one on its way out, should not send the list
    /// off before the pointer has stayed there.
    private static let delay: TimeInterval = 0.25

    /// `speed` is in points per second, negative towards the top; zero stops. `onTick` runs on
    /// every step while the drag stays near the edge, also when the list has reached its end:
    /// the frames of what scrolled into view arrive a layout pass after the scroll.
    func scroll(_ scrollView: NSScrollView?, speed: CGFloat, onTick: @escaping () -> Void) {
        guard let scrollView, speed != 0 else { return stop() }
        self.scrollView = scrollView
        self.speed = speed
        self.onTick = onTick
        guard timer == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        enteredZone = now
        lastTick = now
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // A drag may keep the run loop in its event tracking mode.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        onTick = {}
    }

    private func tick() {
        guard let scrollView else { return stop() }
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastTick = now }
        guard now - enteredZone >= Self.delay else { return }
        let clip = scrollView.contentView
        // A hitch must not turn into a jump.
        let distance = speed * min(now - lastTick, 0.05)
        var bounds = clip.bounds
        bounds.origin.y += clip.isFlipped ? distance : -distance
        // Keeps the list inside its content, insets included.
        let target = clip.constrainBoundsRect(bounds).origin
        if abs(target.y - clip.bounds.origin.y) > 0.01 {
            clip.scroll(to: target)
            scrollView.reflectScrolledClipView(clip)
        }
        onTick()
    }
}

extension EnvironmentValues {
    @Entry var projectDropLayout: ProjectDropLayout?
    @Entry var projectReorder: ProjectReorderState?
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
    @Environment(\.sidebarDropController) private var controller
    @State private var anchor = ProjectListAnchor()

    func body(content: Content) -> some View {
        content
            .background { ProjectListAnchorView(anchor: anchor) }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                guard let island, let layout else { return }
                layout.lists[island] = frame
                layout.anchors[island] = anchor
            }
            // Only this island's headers, and only while there is an order to change. The list's
            // selection would otherwise let a worktree row be dragged too.
            .dragContainer(for: ProjectDragItem.self) { ids -> [ProjectDragItem] in
                guard projects.count > 1 else { return [] }
                return ids.filter { id in projects.contains { $0.id == id } }.map(ProjectDragItem.init)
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
