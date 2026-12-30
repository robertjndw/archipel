import AppKit
import SwiftUI

/// Collapses and expands a column of the window's split view through AppKit: the sidebar, or the
/// inspector.
///
/// NavigationSplitView can animate its column visibility too, but only from inside a SwiftUI
/// animation, and then everything in the window that changes with the sidebar is animated by
/// SwiftUI on the main thread on top of the split's own resize. In a release build on a 120 Hz
/// display that served 59% of the frames with one terminal open and 14% with a chat next to a
/// terminal. The split view item's own animation serves 77% and 55%. The inspector's column
/// resizes the same panes, so it goes the same way.
@MainActor
final class SplitColumn {
    let behavior: NSSplitViewItem.Behavior
    fileprivate weak var anchor: NSView?
    private weak var item: NSSplitViewItem?
    private var observation: NSKeyValueObservation?
    /// Called when the column starts to collapse or expand, whoever asked for it: this class, the
    /// View menu's own item, a drag of the divider past the column's minimum, or a window too
    /// narrow to keep it.
    fileprivate var onCollapse: (Bool) -> Void = { _ in }

    init(behavior: NSSplitViewItem.Behavior) {
        self.behavior = behavior
    }

    /// Whether the column's item was found, and with it whether `onCollapse` is ever called.
    var isAttached: Bool { item != nil }

    /// How much width the columns beside this one gain or lose when it goes to `isCollapsed`. Nil when
    /// it is there already or the split view is not in the window yet.
    func widthChange(collapsing isCollapsed: Bool) -> CGFloat? {
        guard let item = splitItem(), item.isCollapsed != isCollapsed else { return nil }
        // A collapsed column's view keeps the width it comes back with.
        let width = item.viewController.view.frame.width
        return isCollapsed ? width : -width
    }

    /// The column's view. Nil until the split view is in the window.
    var columnView: NSView? { splitItem()?.viewController.view }

    /// False when the split view is not in the window yet, and nothing was done. `completion` runs
    /// once the column has arrived, right away when it is not animated or already there.
    func setCollapsed(_ isCollapsed: Bool, animated: Bool, completion: (@MainActor () -> Void)? = nil) -> Bool {
        guard let item = splitItem() else { return false }
        guard item.isCollapsed != isCollapsed else {
            completion?()
            return true
        }
        guard animated else {
            item.isCollapsed = isCollapsed
            completion?()
            return true
        }
        guard let completion else {
            item.animator().isCollapsed = isCollapsed
            return true
        }
        NSAnimationContext.runAnimationGroup { _ in
            item.animator().isCollapsed = isCollapsed
        } completionHandler: {
            MainActor.assumeIsolated { completion() }
        }
        return true
    }

    fileprivate func attachIfNeeded() {
        _ = splitItem()
    }

    private func splitItem() -> NSSplitViewItem? {
        if let item { return item }
        guard let content = anchor?.window?.contentView, let found = Self.findItem(with: behavior, in: content) else { return nil }
        item = found
        // The item changes when the animation starts. SwiftUI only writes the column visibility
        // back once it is over, and the menu and the palette would name the wrong action until then.
        observation = found.observe(\.isCollapsed, options: [.new]) { [weak self] _, change in
            guard let isCollapsed = change.newValue else { return }
            MainActor.assumeIsolated { self?.onCollapse(isCollapsed) }
        }
        return found
    }

    /// The column's item in the split view SwiftUI made for the NavigationSplitView.
    private static func findItem(with behavior: NSSplitViewItem.Behavior, in view: NSView) -> NSSplitViewItem? {
        if let split = view as? NSSplitView, let controller = split.delegate as? NSSplitViewController,
           let item = controller.splitViewItems.first(where: { $0.behavior == behavior }) {
            return item
        }
        for subview in view.subviews {
            if let item = findItem(with: behavior, in: subview) { return item }
        }
        return nil
    }
}

extension View {
    /// Lets `column` reach its column of the window this view is in. `onCollapse` is told
    /// whenever the column starts to collapse or expand.
    func splitColumn(_ column: SplitColumn, onCollapse: @escaping (Bool) -> Void) -> some View {
        background { SplitColumnAnchor(column: column, onCollapse: onCollapse) }
    }
}

private struct SplitColumnAnchor: NSViewRepresentable {
    let column: SplitColumn
    let onCollapse: (Bool) -> Void

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.column = column
        column.anchor = view
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) {
        column.onCollapse = onCollapse
        // The split view may not exist yet when this view lands in the window.
        column.attachIfNeeded()
    }

    final class Anchor: NSView {
        weak var column: SplitColumn?

        // It sits behind the window's content and must never take a click.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { column?.attachIfNeeded() }
        }
    }
}
