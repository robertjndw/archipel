import AppKit
import SwiftUI

extension View {
    /// Runs `action` for a plain click on the list's only selected row. The selection doesn't change then,
    /// so `onChange` misses it.
    ///
    /// Reads mouse events, because a gesture on the rows would get in the way of the list's own selection
    /// and drags. `controls` says when the pointer is on a button in a row.
    func onSelectedRowClick(ignoring controls: RowControls? = nil, perform action: @escaping () -> Void) -> some View {
        background { RowClickReader(controls: controls, action: action).accessibilityHidden(true) }
    }
}

/// Whether the pointer is on a row's buttons. A class, so that a change doesn't redraw the list.
@MainActor
final class RowControls {
    private var row: AnyHashable?

    var isHovered: Bool { row != nil }

    func hover(_ isHovered: Bool, in row: some Hashable) {
        if isHovered { self.row = row } else { leave(row) }
    }

    /// Also for a row that goes away under the pointer, which gets no hover event for that.
    func leave(_ row: some Hashable) {
        if self.row == AnyHashable(row) { self.row = nil }
    }
}

private struct RowClickReader: NSViewRepresentable {
    let controls: RowControls?
    let action: () -> Void

    func makeNSView(context: Context) -> RowClickView { RowClickView() }

    func updateNSView(_ view: RowClickView, context: Context) {
        view.controls = controls
        view.action = action
    }
}

final class RowClickView: NSView {
    var controls: RowControls?
    var action: (() -> Void)?
    private var monitor: Any?
    private var press: Press?

    struct Press {
        weak var table: NSTableView?
        var row: Int
        var location: NSPoint
    }

    /// How far the pointer may move in a click.
    private static let slop: CGFloat = 4

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stop() } else if monitor == nil { start() }
    }

    private func start() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated { self?.see(event) }
            return event
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        press = nil
    }

    private func see(_ event: NSEvent) {
        guard event.type == .leftMouseDown else { return finish(at: event.locationInWindow) }
        press = press(for: event)
        guard press != nil else { return }
        // The table tracks the mouse in its own event loop, so the monitor never sees the release. The
        // default mode only runs again once that loop has ended.
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let window = self.window, NSEvent.pressedMouseButtons & 1 == 0 else { return }
                self.finish(at: window.mouseLocationOutsideOfEventStream)
            }
        }
    }

    /// Nil unless the row under the pointer is the only one selected, as it was before the click.
    func press(for event: NSEvent) -> Press? {
        guard let window, event.window === window, window.isKeyWindow, event.clickCount == 1,
              event.modifierFlags.isDisjoint(with: [.command, .shift, .option, .control]),
              controls?.isHovered != true, !isHiddenOrHasHiddenAncestor,
              bounds.contains(convert(event.locationInWindow, from: nil)),
              let content = window.contentView,
              let hit = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow),
              let table = sequence(first: hit, next: \.superview).first(where: { $0 is NSTableView }) as? NSTableView
        else { return nil }
        let row = table.row(at: table.convert(event.locationInWindow, from: nil))
        guard row >= 0, table.selectedRowIndexes == [row] else { return nil }
        return Press(table: table, row: row, location: event.locationInWindow)
    }

    private func finish(at location: NSPoint) {
        guard let press else { return }
        self.press = nil
        guard isClick(press, endingAt: location) else { return }
        action?()
    }

    /// Not a drag, and the list still has only that row selected.
    func isClick(_ press: Press, endingAt location: NSPoint) -> Bool {
        abs(location.x - press.location.x) <= Self.slop && abs(location.y - press.location.y) <= Self.slop
            && press.table?.selectedRowIndexes == [press.row]
    }
}
