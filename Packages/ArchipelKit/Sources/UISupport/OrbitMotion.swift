import AppKit
import SwiftUI

/// One full round of the moons as evenly spaced poses, the last of which is the first again.
struct OrbitTrack: Equatable {
    var duration: TimeInterval
    /// By moon, then by time.
    var poses: [[OrbitMoon]]

    static let circling = OrbitTrack(duration: OrbitGeometry.period, steps: 240, pose: OrbitGeometry.moons)
    static let standing = OrbitTrack(duration: OrbitGeometry.standingPeriod, steps: 36, pose: OrbitGeometry.standing)

    init(duration: TimeInterval, steps: Int, pose: (TimeInterval) -> [OrbitMoon]) {
        self.duration = duration
        let frames = (0...steps).map { pose(duration * Double($0) / Double(steps)) }
        poses = (0..<OrbitGeometry.moonCount).map { moon in frames.map { $0[moon] } }
    }

    /// When the round that is under way at `now` began. Every indicator counts its rounds from the
    /// same zero, so two of them turn together, and one whose view is rebuilt carries on where it
    /// was instead of starting over.
    func start(at now: TimeInterval) -> TimeInterval {
        now - now.truncatingRemainder(dividingBy: duration)
    }
}

/// The three moons as layers with repeating animations, which the window server plays. Drawn by
/// SwiftUI, every frame would lay out the whole window on the main thread, for as long as an
/// agent works.
struct OrbitMotion: NSViewRepresentable {
    let side: CGFloat
    let isStanding: Bool

    func makeNSView(context: Context) -> OrbitView { OrbitView() }

    func updateNSView(_ view: OrbitView, context: Context) {
        // Resolved here and not taken from the view's appearance, so that it follows a color scheme
        // or contrast set anywhere above, like the text beside it.
        let color = Color.primary.resolve(in: context.environment).cgColor
        view.look = OrbitView.Look(side: side, isStanding: isStanding, color: color)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: OrbitView, context: Context) -> CGSize? {
        CGSize(width: side, height: side)
    }
}

final class OrbitView: NSView {
    struct Look: Equatable {
        var side: CGFloat
        var isStanding: Bool
        var color: CGColor
    }

    static let animationKey = "orbit"

    let moons = (0..<OrbitGeometry.moonCount).map { _ in CALayer() }

    var look: Look? {
        didSet {
            guard look != oldValue else { return }
            apply(restarts: look?.side != oldValue?.side || look?.isStanding != oldValue?.isStanding)
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        moons.forEach { layer?.addSublayer($0) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The geometry counts downwards, like SwiftUI.
    override var isFlipped: Bool { true }

    /// Clicks are for the row or button around it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Core Animation may drop a layer's animations while it is in no window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { apply(restarts: true) }
    }

    private func apply(restarts: Bool) {
        guard let look, let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let track = look.isStanding ? OrbitTrack.standing : .circling
        let now = layer.convertTime(CACurrentMediaTime(), from: nil)
        for (moon, poses) in zip(moons, track.poses) {
            moon.backgroundColor = look.color
            guard restarts, let first = poses.first, let largest = poses.map(\.radius).max() else { continue }
            let radius = largest * look.side
            moon.bounds = CGRect(x: 0, y: 0, width: 2 * radius, height: 2 * radius)
            moon.cornerRadius = radius
            // Where the moons are without an animation, which is what a snapshot of the view shows.
            moon.position = position(of: first, side: look.side)
            moon.transform = CATransform3DMakeScale(first.radius / largest, first.radius / largest, 1)
            moon.opacity = Float(opacity(of: first))

            let round = CAAnimationGroup()
            round.animations = [
                keyframes("position", poses.map { position(of: $0, side: look.side) }, over: track.duration),
                keyframes("transform.scale", poses.map { $0.radius / largest }, over: track.duration),
                keyframes("opacity", poses.map(opacity), over: track.duration),
            ]
            round.duration = track.duration
            round.repeatCount = .infinity
            round.isRemovedOnCompletion = false
            round.beginTime = track.start(at: now)
            moon.add(round, forKey: Self.animationKey)
        }
    }

    private func position(of moon: OrbitMoon, side: CGFloat) -> CGPoint {
        CGPoint(x: (0.5 + moon.center.x) * side, y: (0.5 + moon.center.y) * side)
    }

    /// A touch under the text beside it, so a row of them does not outweigh the titles.
    private func opacity(of moon: OrbitMoon) -> Double { 0.8 * moon.opacity }

    private func keyframes(_ keyPath: String, _ values: [Any], over duration: TimeInterval) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        animation.duration = duration
        return animation
    }
}
