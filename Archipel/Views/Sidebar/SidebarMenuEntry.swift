import AppKit
import SwiftUI

/// A menu written down once for the two ways the sidebar shows it: as the content of a
/// `.contextMenu`, and as an AppKit menu popped from a button. A button next to state that changes
/// while its menu is open needs the AppKit one (see PopUpMenu.swift); a context menu is fine as
/// SwiftUI content. Building both from the same entries keeps them from drifting apart.
enum SidebarMenuEntry {
    /// `alternate` replaces the button while Option is held, like Option in the Finder's File menu.
    case button(SidebarMenuButton, alternate: SidebarMenuButton? = nil)
    case submenu(title: String, symbol: String, isEnabled: Bool = true, identifier: String? = nil, entries: [SidebarMenuEntry])
    case divider

    /// The same entries, all of them disabled when `disabled` is set, the way `.disabled` on a
    /// group of menu items would.
    func disabled(_ disabled: Bool) -> SidebarMenuEntry {
        guard disabled else { return self }
        switch self {
        case .button(var button, let alternate):
            button.isEnabled = false
            var alternate = alternate
            alternate?.isEnabled = false
            return .button(button, alternate: alternate)
        case .submenu(let title, let symbol, _, let identifier, let entries):
            return .submenu(title: title, symbol: symbol, isEnabled: false, identifier: identifier, entries: entries.map { $0.disabled(true) })
        case .divider:
            return .divider
        }
    }
}

struct SidebarMenuButton {
    var title: String
    /// An SF Symbol or one of the agent logos in the asset catalog.
    var symbol: String?
    var isEnabled = true
    /// The tooltip, for an item that needs to say why it is disabled.
    var help: String?
    /// Only the SwiftUI menu shows this. NSMenu has no destructive style, so the AppKit menu
    /// leaves the title as it is.
    var isDestructive = false
    var action: () -> Void
}

extension Array where Element == SidebarMenuEntry {
    func disabled(_ disabled: Bool) -> [SidebarMenuEntry] {
        map { $0.disabled(disabled) }
    }

    /// The entries as an AppKit menu. `actions` has to outlive the menu, see `MenuActions`.
    func menu(actions: MenuActions) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in self {
            switch entry {
            case .button(let button, let alternate):
                let item = Self.item(for: button, actions: actions)
                menu.addItem(item)
                if let alternate {
                    let other = Self.item(for: alternate, actions: actions)
                    item.keyEquivalentModifierMask = []
                    other.keyEquivalentModifierMask = .option
                    other.isAlternate = true
                    menu.addItem(other)
                }
            case .submenu(let title, let symbol, let isEnabled, let identifier, let entries):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.image = Self.image(symbol)
                item.isEnabled = isEnabled
                item.submenu = entries.menu(actions: actions)
                if let identifier { item.identifier = NSUserInterfaceItemIdentifier(identifier) }
                menu.addItem(item)
            case .divider:
                // SwiftUI drops dividers that would separate nothing, and the context menu built
                // from the same entries does not show them either.
                if let last = menu.items.last, !last.isSeparatorItem { menu.addItem(.separator()) }
            }
        }
        if menu.items.last?.isSeparatorItem == true { menu.removeItem(at: menu.items.count - 1) }
        return menu
    }

    private static func item(for button: SidebarMenuButton, actions: MenuActions) -> NSMenuItem {
        let item = actions.item(button.title, enabled: button.isEnabled, action: button.action)
        item.image = image(button.symbol)
        item.toolTip = button.help
        return item
    }

    /// What `Image(symbol:)` shows, as an NSImage: an agent logo from the asset catalog in its own
    /// colors, or an SF Symbol.
    private static func image(_ name: String?) -> NSImage? {
        guard let name else { return nil }
        if let logo = NSImage(symbolName: name, bundle: .main, variableValue: 0) {
            return logo.withSymbolConfiguration(.preferringMulticolor()) ?? logo
        }
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }
}

/// The entries as the content of a SwiftUI menu.
struct SidebarMenuContent: View {
    let entries: [SidebarMenuEntry]

    var body: some View {
        // By position: the entries are rebuilt with every render and have no identity of their own.
        ForEach(entries.indices, id: \.self) { index in
            entry(entries[index])
        }
    }

    @ViewBuilder
    private func entry(_ entry: SidebarMenuEntry) -> some View {
        switch entry {
        case .button(let button, let alternate):
            if let alternate {
                // Becomes an alternate NSMenuItem, shown while Option is held.
                self.button(button).modifierKeyAlternate(.option) { self.button(alternate) }
            } else {
                self.button(button)
            }
        case .submenu(let title, let symbol, let isEnabled, _, let entries):
            Menu(title, systemImage: symbol) {
                SidebarMenuContent(entries: entries)
            }
            .disabled(!isEnabled)
        case .divider:
            Divider()
        }
    }

    /// One Button whatever its label, so the Option alternate always has a single item to replace.
    private func button(_ button: SidebarMenuButton) -> some View {
        Button(role: button.isDestructive ? .destructive : nil, action: button.action) {
            if let symbol = button.symbol {
                Label(button.title, symbol: symbol)
            } else {
                Text(button.title)
            }
        }
        .disabled(!button.isEnabled)
        .help(button.help ?? "")
    }
}
