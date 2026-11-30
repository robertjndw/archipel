import AppKit
import SwiftUI

// Menus that pop from AppKit instead of a SwiftUI `Menu`. SwiftUI rewrites the items of an open
// `Menu` on every render of the window, which closes any submenu and can swallow a click. Wherever
// a menu sits next to state that changes while it is open (a session printing output, a run
// making progress), build an `NSMenu` and pop it from a `MenuAnchor` instead.

/// NSMenuItem holds its target weakly, so the caller has to keep this around.
@MainActor
final class MenuActions: NSObject {
    private var actions: [() -> Void] = []

    func item(_ title: String, enabled: Bool = true, action: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(choose(_:)), keyEquivalent: "")
        item.target = self
        item.tag = actions.count
        item.isEnabled = enabled
        actions.append(action)
        return item
    }

    /// An item of a choice among several: the current one is checked, and each can say in a second
    /// line what choosing it means.
    func choice(_ title: String, subtitle: String? = nil, isCurrent: Bool, action: @escaping () -> Void) -> NSMenuItem {
        let item = item(title, action: action)
        item.state = isCurrent ? .on : .off
        item.subtitle = subtitle
        return item
    }

    @objc private func choose(_ sender: NSMenuItem) {
        actions[sender.tag]()
    }
}

/// Gives the menu an NSView to position itself against.
@MainActor
final class MenuAnchor {
    weak var view: NSView?

    /// Opens `menu` below the anchored view, like a pull-down. Blocks until the menu closes.
    func popUp(_ menu: NSMenu) {
        guard let view else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.maxY + 4), in: view)
    }
}

struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor

    func makeNSView(context: Context) -> NSView {
        let view = AnchorView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        anchor.view = view
    }

    /// Flipped so `bounds.maxY` is the bottom edge of the button. Returns nil from hitTest so clicks
    /// go to the button.
    private final class AnchorView: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
