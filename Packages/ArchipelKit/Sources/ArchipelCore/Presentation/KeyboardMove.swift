/// Who has a window's keyboard, seen from its tabs.
public enum KeyboardHolder: Sendable, CaseIterable {
    case nobody
    /// The tab the focused pane shows.
    case shownTab
    /// Another pane, or the tab the focused pane showed before.
    case otherTab
    /// A text field outside the panes that is being edited, such as the commit message.
    case textField
    /// A list outside the panes, such as the sidebar.
    case list
}

/// Why the keyboard might go to the tab the focused pane shows. One rule for every kind of tab
/// and every way to get to one.
public enum KeyboardMove: Sendable, CaseIterable {
    /// The user went to a tab or a worktree: a click, a shortcut, the palette, a jump.
    case wentToTab
    /// The user clicked into another pane, on something that may not take the keyboard itself.
    case enteredPane
    /// Another tab came to the front without being asked for by name, such as when the one before
    /// it was closed or a list opened a file.
    case tabChanged
    /// The user moves through the sidebar with the keys, and the next one is meant for it too.
    case browsing

    public func takesKeyboard(from holder: KeyboardHolder) -> Bool {
        switch holder {
        case .shownTab: false
        case .nobody, .otherTab: self != .browsing
        case .list: self == .wentToTab || self == .enteredPane
        case .textField: self == .wentToTab
        }
    }
}
