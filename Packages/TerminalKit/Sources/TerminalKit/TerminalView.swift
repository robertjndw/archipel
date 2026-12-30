import AppKit
import SwiftUI

/// The outline a terminal shows around itself while something is dragged onto it, so a host can match
/// it to its own.
public struct TerminalDropOutline: Equatable {
    /// Nil for the system's accent color.
    public var tint: NSColor?
    public var inset: CGFloat
    public var cornerRadius: CGFloat
    public var lineWidth: CGFloat
    public var fillOpacity: Double

    public init(tint: NSColor? = nil, inset: CGFloat = 0, cornerRadius: CGFloat = 0, lineWidth: CGFloat = 1.5, fillOpacity: Double = 0.12) {
        self.tint = tint
        self.inset = inset
        self.cornerRadius = cornerRadius
        self.lineWidth = lineWidth
        self.fillOpacity = fillOpacity
    }
}

/// Mounts a session's view. The session outlives any number of mounts; the
/// same NSView moves into whichever TerminalView most recently showed it.
/// Unmounted sessions stop rendering but their processes keep running.
public struct TerminalView: NSViewRepresentable {
    public let session: TerminalSession
    /// Make the terminal first responder once it lands in a window, and again whenever this turns
    /// true while it is there, unless something else in the window has the keyboard. A host showing
    /// several terminals sets it for one of them.
    public var focusOnMount: Bool
    public var dropOutline: TerminalDropOutline

    public init(session: TerminalSession, focusOnMount: Bool = true, dropOutline: TerminalDropOutline = TerminalDropOutline()) {
        self.session = session
        self.focusOnMount = focusOnMount
        self.dropOutline = dropOutline
    }

    public func makeNSView(context: Context) -> NSView {
        let host = TerminalHostView()
        host.mount(session, focusOnMount: focusOnMount)
        (session.view as? SurfaceView)?.dropOutline = dropOutline
        return host
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? TerminalHostView)?.mount(session, focusOnMount: focusOnMount)
        (session.view as? SurfaceView)?.dropOutline = dropOutline
    }

    public static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        (nsView as? TerminalHostView)?.unmount()
    }
}

/// SwiftUI owns this container; the session's view is only ever a guest in
/// it. That keeps SwiftUI from tearing down the surface view itself.
private final class TerminalHostView: NSView {
    private var session: TerminalSession?
    private var focusOnMount = true

    func mount(_ session: TerminalSession, focusOnMount: Bool) {
        let gainedFocus = focusOnMount && !self.focusOnMount
        self.focusOnMount = focusOnMount
        if self.session !== session {
            unmount()
            self.session = session
        }
        let view = session.view
        guard view.superview !== self else {
            // The host's focus came to a terminal that is on screen already: its pane was closed
            // from under the keyboard, or a split was undone. Nothing mounts then, and without
            // this the keys would go nowhere until a click.
            if gainedFocus, window != nil { focusSoon() }
            return
        }
        view.removeFromSuperview()
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
        if window != nil { focusSoon() }
    }

    func unmount() {
        // Another host may already have adopted the view; leave it there.
        if let view = session?.view, view.superview === self {
            view.removeFromSuperview()
        }
        session = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { focusSoon() }
    }

    private func focusSoon() {
        guard focusOnMount else { return }
        // SwiftUI inserts the host before the window finishes its own
        // responder setup; focusing synchronously can be overridden.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let session = self.session, session.view.superview === self,
                      let window = self.window, self.isKeyboardFree(in: window)
                else { return }
                session.focus()
            }
        }
    }

    /// A session can land in the window long after the user asked for it (it had to launch first),
    /// and by then they may be typing elsewhere in the window or moving through a list with the
    /// keys. Taking the keyboard would send the rest of that into the terminal. A host that wants
    /// it to go there takes it from whoever has it first.
    ///
    /// A sheet needs no such care: it is a window of its own, and becoming first responder
    /// underneath it is what gives the terminal the keys once the sheet is gone.
    private func isKeyboardFree(in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder, responder !== window else { return true }
        // A hosting view is left as first responder when the SwiftUI view that had the focus goes.
        return (responder as? NSView).map(isDescendant(of:)) ?? false
    }
}
