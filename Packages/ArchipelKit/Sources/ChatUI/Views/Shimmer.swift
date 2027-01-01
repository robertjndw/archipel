import AppKit
import SwiftUI
import UISupport

/// How the band of light crosses the text.
enum ShimmerSweep {
    /// One pass and the pause after it. The pause is what keeps the sweep from reading as a
    /// progress bar that never fills.
    static let period: TimeInterval = 2.2
    /// The part of a period the band is on its way.
    static let travel: TimeInterval = 1.5
    /// Half the band's width, in widths of the text. Wide enough for a soft swell, not a line.
    static let halfWidth = 0.35

    /// The band's middle in widths of the text: from just before the first glyph to just past
    /// the last, where it waits out the rest of the period.
    static func center(at time: TimeInterval) -> Double {
        let elapsed = time.truncatingRemainder(dividingBy: period)
        let progress = min(max(elapsed / travel, 0), 1)
        return -halfWidth + progress * (1 + 2 * halfWidth)
    }

    /// When the current period began. Every shimmer counts from the same zero, so two of
    /// them move together, and one whose view is rebuilt carries on where it was.
    static func start(at now: TimeInterval) -> TimeInterval {
        now - now.truncatingRemainder(dividingBy: period)
    }

    /// The color to lay over text drawn in `base` so that both together look like `highlight`. Label
    /// colors are translucent, so putting `highlight` straight on top would come out too strong.
    static func light(from base: Color.Resolved, to highlight: Color.Resolved) -> Color.Resolved {
        guard base.opacity < 1, highlight.opacity > base.opacity else { return highlight }
        let opacity = 1 - (1 - highlight.opacity) / (1 - base.opacity)
        func channel(_ value: KeyPath<Color.Resolved, Float>) -> Float {
            let missing = highlight[keyPath: value] * highlight.opacity - base[keyPath: value] * base.opacity * (1 - opacity)
            return min(max(missing / opacity, 0), 1)
        }
        return Color.Resolved(red: channel(\.red), green: channel(\.green), blue: channel(\.blue), opacity: opacity)
    }
}

/// Lets a soft band of light pass over text again and again, the way the system shows that
/// something is at work, with no shape next to the text.
///
/// It sets the text's color, from `base` to `highlight` inside the band, so the text must not set
/// one itself. Stands still under Reduce Motion and while it cannot be seen: scrolled away, or in a
/// window that is covered or minimized.
///
/// The light is a second copy of the text in the highlight color, behind a mask that the window server
/// moves. Changing the text's color in SwiftUI on every frame took 12 to 28% of a core for as long as an
/// agent was thinking.
private struct Shimmer: ViewModifier {
    let isActive: Bool
    let base: Color
    let highlight: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Assumed until a scroll view says otherwise: outside one nothing ever reports.
    @State private var isOnScreen = true
    @State private var isInSight = true

    func body(content: Content) -> some View {
        let moves = isActive && !reduceMotion
        // The text is the same view whether it moves or not, so turning the shimmer off never
        // rebuilds it and drops a transition it is in the middle of.
        ShimmerLayers {
            content.foregroundStyle(base)
            if moves, isOnScreen, isInSight {
                content
                    .foregroundStyle(ShimmerLight(base: base, highlight: highlight))
                    .mask { ShimmerBand() }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { isOnScreen = $0 }
        .onSightChange(isEnabled: moves) { isInSight = $0 }
    }
}

/// Lays the light over the text and proposes the same size to both. An overlay would only get the size the
/// text took, and a title truncated in the middle would then be cut in a different place.
private struct ShimmerLayers: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(proposal) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews { subview.place(at: bounds.origin, proposal: proposal) }
    }

    func spacing(subviews: Subviews, cache: inout ()) -> ViewSpacing {
        subviews.first?.spacing ?? ViewSpacing()
    }

    func explicitAlignment(
        of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) -> CGFloat? {
        subviews.first?.dimensions(in: proposal)[explicit: guide].map { bounds.minX + $0 }
    }

    /// Passes on the baselines, for rows that align their texts by them.
    func explicitAlignment(
        of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) -> CGFloat? {
        subviews.first?.dimensions(in: proposal)[explicit: guide].map { bounds.minY + $0 }
    }
}

/// See `ShimmerSweep.light`.
private struct ShimmerLight: ShapeStyle {
    let base: Color
    let highlight: Color

    func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        ShimmerSweep.light(from: base.resolve(in: environment), to: highlight.resolve(in: environment))
    }
}

private struct ShimmerBand: NSViewRepresentable {
    func makeNSView(context: Context) -> ShimmerBandView { ShimmerBandView() }

    func updateNSView(_ view: ShimmerBandView, context: Context) {
        view.isRightToLeft = context.environment.layoutDirection == .rightToLeft
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ShimmerBandView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
}

/// The band as a mask: opaque in its middle, clear at both edges and everywhere else.
final class ShimmerBandView: NSView {
    static let animationKey = "archipel.shimmer"

    let band = CAGradientLayer()

    var isRightToLeft = false {
        didSet { if isRightToLeft != oldValue { sweep() } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        band.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        layer?.addSublayer(band)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        withoutActions { band.frame = bounds }
    }

    /// Core Animation may drop a layer's animations while it is in no window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { sweep() }
    }

    private func sweep() {
        guard let layer else { return }
        withoutActions {
            // Off the text while no animation runs, which is also what a snapshot of the view shows.
            band.startPoint = point(at: 0, offset: -ShimmerSweep.halfWidth)
            band.endPoint = point(at: 0, offset: ShimmerSweep.halfWidth)
            let sweep = CAAnimationGroup()
            // Gradient points are relative to the layer's width, so this still fits when the text changes.
            sweep.animations = [
                movement("startPoint", offset: -ShimmerSweep.halfWidth),
                movement("endPoint", offset: ShimmerSweep.halfWidth),
            ]
            sweep.duration = ShimmerSweep.period
            sweep.repeatCount = .infinity
            sweep.isRemovedOnCompletion = false
            sweep.beginTime = ShimmerSweep.start(at: layer.convertTime(CACurrentMediaTime(), from: nil))
            // A band this soft looks no better at 120 Hz.
            sweep.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            band.add(sweep, forKey: Self.animationKey)
        }
    }

    private func movement(_ keyPath: String, offset: Double) -> CAAnimation {
        let movement = CAKeyframeAnimation(keyPath: keyPath)
        let times = [0, ShimmerSweep.travel, ShimmerSweep.period]
        // It waits past the text until the period ends, so the jump back isn't visible.
        movement.values = [0, ShimmerSweep.travel, ShimmerSweep.travel].map { NSValue(point: point(at: $0, offset: offset)) }
        movement.keyTimes = times.map { NSNumber(value: $0 / ShimmerSweep.period) }
        movement.duration = ShimmerSweep.period
        return movement
    }

    private func point(at time: TimeInterval, offset: Double) -> CGPoint {
        let x = ShimmerSweep.center(at: time) + offset
        return CGPoint(x: isRightToLeft ? 1 - x : x, y: 0.5)
    }

    private func withoutActions(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}

extension View {
    /// Shows that the text stands for work going on, with a band of light passing over it while
    /// `isActive`. The text is drawn in `base` and reaches `highlight` inside the band.
    public func shimmer(isActive: Bool = true, base: Color = .secondary, highlight: Color = .primary) -> some View {
        modifier(Shimmer(isActive: isActive, base: base, highlight: highlight))
    }
}

#if DEBUG
#Preview("Shimmer") {
    VStack(alignment: .leading, spacing: 14) {
        Text("Working").shimmer()
        Text("Reading ChatTranscriptView.swift").shimmer()
        Text("Standing still").shimmer(isActive: false)
    }
    .zoomedFont(.callout)
    .padding(30)
    .frame(width: 320, alignment: .leading)
    .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Shimmer, Dark") {
    VStack(alignment: .leading, spacing: 14) {
        Text("Working").shimmer()
        Text("Reading ChatTranscriptView.swift").shimmer()
    }
    .zoomedFont(.callout)
    .padding(30)
    .frame(width: 320, alignment: .leading)
    .background(Color(nsColor: .textBackgroundColor))
    .preferredColorScheme(.dark)
}
#endif
