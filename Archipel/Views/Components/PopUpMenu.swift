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

/// Put over a control to give it a context menu. Right-clicks and Control-clicks open the menu, all
/// other clicks reach the control. Not `.contextMenu`, since that is a SwiftUI `Menu` underneath.
struct ContextMenuCatcher: NSViewRepresentable {
    /// Builds the menu each time it opens. The actions passed in live until the menu closes.
    let menu: (MenuActions) -> NSMenu

    func makeNSView(context: Context) -> NSView {
        let view = CatcherView()
        view.makeMenu = menu
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view as? CatcherView)?.makeMenu = menu
    }

    private final class CatcherView: NSView {
        var makeMenu: ((MenuActions) -> NSMenu)?

        /// Plain clicks, hovers and drags have to reach the control underneath, so only claim
        /// the clicks meant for the menu.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, Self.asksForMenu(event) else { return nil }
            return super.hitTest(point)
        }

        override func rightMouseDown(with event: NSEvent) {
            popUp(with: event)
        }

        override func mouseDown(with event: NSEvent) {
            popUp(with: event)
        }

        private func popUp(with event: NSEvent) {
            guard let makeMenu else { return }
            let actions = MenuActions()
            // Blocks until the menu closes, so `actions` lives long enough.
            NSMenu.popUpContextMenu(makeMenu(actions), with: event, for: self)
        }

        private static func asksForMenu(_ event: NSEvent) -> Bool {
            switch event.type {
            case .rightMouseDown: true
            case .leftMouseDown: event.modifierFlags.contains(.control)
            default: false
            }
        }
    }
}
