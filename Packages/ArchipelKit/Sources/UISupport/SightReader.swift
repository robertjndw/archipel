import AppKit
import SwiftUI

extension View {
    /// Reports whether the view can be seen, once at the start and then on every change. It is out
    /// of sight when its window is covered, minimized or closed, or when an AppKit view above it is
    /// hidden. SwiftUI keeps running a `TimelineView` in all of these. For scrolling, use
    /// `onScrollVisibilityChange`.
    public func onSightChange(isEnabled: Bool = true, _ action: @escaping (Bool) -> Void) -> some View {
        background {
            if isEnabled { SightReader(action: action).accessibilityHidden(true) }
        }
    }
}

private struct SightReader: NSViewRepresentable {
    let action: (Bool) -> Void

    func makeNSView(context: Context) -> SightView { SightView() }
    func updateNSView(_ view: SightView, context: Context) { view.action = action }
}

final class SightView: NSView {
    var action: ((Bool) -> Void)?
    private var reported: Bool?

    var isInSight: Bool {
        window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        let name = NSWindow.didChangeOcclusionStateNotification
        if let window { NotificationCenter.default.removeObserver(self, name: name, object: window) }
        if let newWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(report), name: name, object: newWindow)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        report()
    }

    override func viewDidHide() {
        super.viewDidHide()
        report()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        report()
    }

    /// On the next turn of the main queue, since SwiftUI can be in the middle of an update here,
    /// where changing state is not allowed.
    @objc private func report() {
        DispatchQueue.main.async { [weak self] in
            guard let self, isInSight != reported else { return }
            reported = isInSight
            action?(isInSight)
        }
    }
}
