import AppKit
import SwiftUI

/// Collapses and expands the sidebar column through AppKit.
///
/// NavigationSplitView can animate its column visibility too, but only from inside a SwiftUI
/// animation, and then everything in the window that changes with the sidebar is animated by
/// SwiftUI on the main thread on top of the split's own resize. In a release build on a 120 Hz
/// display that served 59% of the frames with one terminal open and 14% with a chat next to a
/// terminal. The split view item's own animation serves 77% and 55%.
@MainActor
final class SidebarSplit {
    fileprivate weak var anchor: NSView?
    private weak var item: NSSplitViewItem?
    private var observation: NSKeyValueObservation?
    /// Called when the column starts to collapse or expand, whoever asked for it: this class, the
    /// View menu's own item, or a drag of the divider past the column's minimum.
    fileprivate var onCollapse: (Bool) -> Void = { _ in }

    /// Whether the sidebar's item was found, and with it whether `onCollapse` is ever called.
    var isAttached: Bool { item != nil }

    /// The sidebar column's view. Nil until the split view is in the window.
    var sidebarView: NSView? { sidebarItem()?.viewController.view }

    /// False when the split view is not in the window yet, and nothing was done.
    func setCollapsed(_ isCollapsed: Bool, animated: Bool) -> Bool {
        guard let item = sidebarItem() else { return false }
        guard item.isCollapsed != isCollapsed else { return true }
        if animated {
            item.animator().isCollapsed = isCollapsed
        } else {
            item.isCollapsed = isCollapsed
        }
        return true
    }

    fileprivate func attachIfNeeded() {
        _ = sidebarItem()
    }

    private func sidebarItem() -> NSSplitViewItem? {
        if let item { return item }
        guard let content = anchor?.window?.contentView, let found = Self.sidebarItem(in: content) else { return nil }
        item = found
        // The item changes when the animation starts. SwiftUI only writes the column visibility
        // back once it is over, and the menu and the palette would name the wrong action until then.
        observation = found.observe(\.isCollapsed, options: [.new]) { [weak self] _, change in
            guard let isCollapsed = change.newValue else { return }
            MainActor.assumeIsolated { self?.onCollapse(isCollapsed) }
        }
        return found
    }

    /// The sidebar's item in the split view SwiftUI made for the NavigationSplitView.
    private static func sidebarItem(in view: NSView) -> NSSplitViewItem? {
        if let split = view as? NSSplitView, let controller = split.delegate as? NSSplitViewController,
           let item = controller.splitViewItems.first(where: { $0.behavior == .sidebar }) {
            return item
        }
        for subview in view.subviews {
            if let item = sidebarItem(in: subview) { return item }
        }
        return nil
    }
}

extension View {
    /// Lets `split` reach the sidebar column of the window this view is in. `onCollapse` is told
    /// whenever the column starts to collapse or expand.
    func sidebarSplit(_ split: SidebarSplit, onCollapse: @escaping (Bool) -> Void) -> some View {
        background { SidebarSplitAnchor(split: split, onCollapse: onCollapse) }
    }
}

private struct SidebarSplitAnchor: NSViewRepresentable {
    let split: SidebarSplit
    let onCollapse: (Bool) -> Void

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.split = split
        split.anchor = view
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) {
        split.onCollapse = onCollapse
        // The split view may not exist yet when this view lands in the window.
        split.attachIfNeeded()
    }

    final class Anchor: NSView {
        weak var split: SidebarSplit?

        // It sits behind the window's content and must never take a click.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { split?.attachIfNeeded() }
        }
    }
}
