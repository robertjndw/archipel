import SwiftUI

/// One moon of the indicator, in units of the indicator's side with the middle at zero.
struct OrbitMoon: Equatable {
    var center: CGPoint
    var radius: Double
    var opacity: Double
}

/// Where the moons are, worked out from the time alone.
///
/// Every indicator on screen reads the same clock, so two of them turn together, and one whose
/// view is rebuilt carries on where it was instead of starting over.
enum OrbitGeometry {
    static let moonCount = 3
    /// The orbit's radius. With the largest moon on it, the drawing still ends inside the frame.
    static let reach = 0.325
    /// How far the circle is flattened by the slant it is seen at.
    static let squash = 0.5
    /// Radians a second: a moon's way around, and the far slower turn of the whole orbit that
    /// keeps a lap from looking like the one before.
    static let speed = 2.7
    static let drift = 0.45

    /// A moon grows and darkens as it comes to the front. Even at the back it stays large and
    /// dark enough to be seen at the size of a tab's glyph.
    static func radius(nearness: Double) -> Double { 0.095 + 0.075 * nearness }
    static func opacity(nearness: Double) -> Double { 0.45 + 0.55 * nearness }

    /// The moons from the farthest to the nearest, which is the order to draw them in.
    static func moons(at time: TimeInterval) -> [OrbitMoon] {
        let tilt = time * drift
        return (0..<moonCount)
            .map { index -> (moon: OrbitMoon, nearness: Double) in
                let angle = time * speed + Double(index) * 2 * .pi / Double(moonCount)
                let x = reach * cos(angle), y = reach * squash * sin(angle)
                let nearness = (sin(angle) + 1) / 2
                let center = CGPoint(x: x * cos(tilt) - y * sin(tilt), y: x * sin(tilt) + y * cos(tilt))
                return (OrbitMoon(center: center, radius: radius(nearness: nearness), opacity: opacity(nearness: nearness)), nearness)
            }
            .sorted { $0.nearness < $1.nearness }
            .map(\.moon)
    }

    /// For Reduce Motion: the moons stand in a triangle and the light passes from one to the
    /// next, so nothing travels and it still says that work goes on.
    static func standing(at time: TimeInterval) -> [OrbitMoon] {
        let lap = 1.8
        return (0..<moonCount).map { index in
            let share = Double(index) / Double(moonCount)
            let angle = share * 2 * .pi - .pi / 2
            let glow = (1 + cos((time / lap - share) * 2 * .pi)) / 2
            return OrbitMoon(
                center: CGPoint(x: 0.29 * cos(angle), y: 0.29 * sin(angle) + 0.04),
                radius: 0.125,
                opacity: 0.35 + 0.65 * glow
            )
        }
    }
}

/// The app's sign that something is at work and there is no telling how long: three moons
/// circling in depth. It stands where the system's spinner would.
///
/// Sized by the control size around it and drawn in the primary label color, not the foreground
/// style around it. Under Reduce Motion the moons stand still and brighten in turn. It rests while
/// scrolled out of view.
public struct OrbitIndicator: View {
    @Environment(\.controlSize) private var controlSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Assumed until a scroll view says otherwise: outside one nothing ever reports.
    @State private var isOnScreen = true

    public init() {}

    /// The system spinner's sizes, except mini: at its 10 points the moons would be specks.
    private var side: CGFloat {
        switch controlSize {
        case .mini: 12
        case .small: 16
        case .regular: 32
        default: 40
        }
    }

    public var body: some View {
        // A slow fade needs few frames; the orbit needs all of them to look like one movement.
        TimelineView(.animation(minimumInterval: reduceMotion ? 1.0 / 20 : nil, paused: !isOnScreen)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            let moons = reduceMotion ? OrbitGeometry.standing(at: time) : OrbitGeometry.moons(at: time)
            Canvas { context, size in
                let side = min(size.width, size.height)
                for moon in moons {
                    let radius = moon.radius * side
                    let rect = CGRect(
                        x: size.width / 2 + moon.center.x * side - radius,
                        y: size.height / 2 + moon.center.y * side - radius,
                        width: 2 * radius,
                        height: 2 * radius
                    )
                    // A touch under the text beside it, so a row of them does not outweigh the titles.
                    context.opacity = 0.8 * moon.opacity
                    // Not `.foreground`: in a sidebar row that is the list's vibrant label style,
                    // and a Canvas fill in it draws nothing.
                    context.fill(Path(ellipseIn: rect), with: .color(.primary))
                }
            }
        }
        .frame(width: side, height: side)
        .onScrollVisibilityChange(threshold: 0.01) { isOnScreen = $0 }
        .accessibilityElement()
        .accessibilityLabel("In progress")
        .accessibilityAddTraits(.updatesFrequently)
    }
}

#if DEBUG
private struct OrbitIndicatorGallery: View {
    var body: some View {
        HStack(spacing: 24) {
            OrbitIndicator().controlSize(.mini)
            OrbitIndicator().controlSize(.small)
            OrbitIndicator()
            OrbitIndicator().controlSize(.large)
        }
        .padding(30)
        .background(Color(nsColor: .textBackgroundColor))
    }
}

#Preview("Orbit") {
    OrbitIndicatorGallery()
}

#Preview("Orbit, Dark") {
    OrbitIndicatorGallery().preferredColorScheme(.dark)
}
#endif
