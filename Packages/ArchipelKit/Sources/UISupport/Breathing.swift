import AppKit
import SwiftUI

public extension View {
    /// Fades this view slowly in and out while `isActive`, to show that something is running. Off under
    /// Reduce Motion.
    ///
    /// For something small, such as a dot or a symbol. The window server plays the fade: a repeating
    /// `symbolEffect` goes through SwiftUI for every frame, and one on a 6 point dot took a third of
    /// a core for as long as an agent worked (macOS 27.3, 120 Hz).
    func breathing(isActive: Bool) -> some View {
        // Sized by a hidden copy. Asked for its own size, the hosting view lays itself out each time,
        // which adds up in a list that measures its rows.
        hidden().overlay { BreathingHost(isActive: isActive, content: self) }
    }
}

private struct BreathingHost<Content: View>: NSViewRepresentable {
    let isActive: Bool
    let content: Content

    func makeNSView(context: Context) -> BreathingView {
        let view = BreathingView(rootView: hosted(in: context.environment))
        // The hidden copy sets the size, so this view doesn't have to compute one.
        view.sizingOptions = []
        return view
    }

    func updateNSView(_ view: BreathingView, context: Context) {
        view.rootView = hosted(in: context.environment)
        view.isBreathing = isActive && !context.environment.accessibilityReduceMotion
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: BreathingView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }

    /// A hosting view starts from an environment of its own, without the font, tint and color scheme
    /// around it.
    private func hosted(in environment: EnvironmentValues) -> AnyView {
        AnyView(content.environment(\.self, environment))
    }
}

/// How a layer fades while something is at work. The menu bar's glyph uses it on a button that is
/// not ours.
@MainActor
public enum BreathingFade {
    static let key = "archipel.breathing"
    public static let dimmest = 0.45

    /// Starts the fade, or leaves a running one alone.
    public static func start(on layer: CALayer) {
        guard layer.animation(forKey: key) == nil else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = dimmest
        fade.duration = 1.4
        fade.autoreverses = true
        fade.repeatCount = .infinity
        fade.isRemovedOnCompletion = false
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(fade, forKey: key)
    }

    /// Ends the fade. With `settles`, the layer comes back to full strength from wherever it is
    /// instead of jumping there.
    public static func stop(on layer: CALayer, settles: Bool) {
        guard layer.animation(forKey: key) != nil else { return }
        let current = layer.presentation()?.opacity ?? layer.opacity
        layer.removeAnimation(forKey: key)
        guard settles, current < 1 else { return }
        let settle = CABasicAnimation(keyPath: "opacity")
        settle.fromValue = current
        settle.toValue = 1.0
        settle.duration = 0.25
        settle.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(settle, forKey: key + ".settle")
    }
}

final class BreathingView: NSHostingView<AnyView> {
    var isBreathing = false {
        didSet { if isBreathing != oldValue { apply() } }
    }

    /// Clicks are for the row or button around it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Core Animation may drop a layer's animations while it is in no window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { apply() }
    }

    private func apply() {
        wantsLayer = true
        guard let layer else { return }
        if isBreathing {
            BreathingFade.start(on: layer)
        } else {
            BreathingFade.stop(on: layer, settles: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        }
    }
}
