import AppKit

extension NSWindow {
    /// Whether nothing else in the window has the keyboard. A view that comes on screen by itself,
    /// some time after the user asked for it, may only take the keyboard then. Without a `view` it
    /// is asked for the window's whole content.
    public func isKeyboardFree(for view: NSView? = nil) -> Bool {
        guard let firstResponder, firstResponder !== self else { return true }
        // A hosting view is left as first responder when the SwiftUI view that had the focus goes.
        guard let holder = firstResponder as? NSView, let view = view ?? contentView else { return false }
        return view.isDescendant(of: holder)
    }
}
