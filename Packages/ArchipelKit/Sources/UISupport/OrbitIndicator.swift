import SwiftUI

/// One moon of the indicator, in units of the indicator's side with the middle at zero.
struct OrbitMoon: Equatable {
    var center: CGPoint
    var radius: Double
    var opacity: Double
}

/// Where the moons are, worked out from the time alone.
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
    /// After one turn of the whole orbit the moons are back where they began, but only while
    /// `speed` is a whole multiple of `drift`. Otherwise the repeating animation jumps.
    static let period = 2 * .pi / drift
    /// For Reduce Motion: how long the light takes to go around the three standing moons.
    static let standingPeriod = 1.8

    /// A moon grows and darkens as it comes to the front. Even at the back it stays large and
    /// dark enough to be seen at the size of a tab's glyph.
    static func radius(nearness: Double) -> Double { 0.095 + 0.075 * nearness }
    static func opacity(nearness: Double) -> Double { 0.45 + 0.55 * nearness }

    /// Always in the same order: the moons share one color, so it does not show which is on top.
    static func moons(at time: TimeInterval) -> [OrbitMoon] {
        let tilt = time * drift
        return (0..<moonCount).map { index in
            let angle = time * speed + Double(index) * 2 * .pi / Double(moonCount)
            let x = reach * cos(angle), y = reach * squash * sin(angle)
            let nearness = (sin(angle) + 1) / 2
            return OrbitMoon(
                center: CGPoint(x: x * cos(tilt) - y * sin(tilt), y: x * sin(tilt) + y * cos(tilt)),
                radius: radius(nearness: nearness),
                opacity: opacity(nearness: nearness)
            )
        }
    }

    /// For Reduce Motion: the moons stand in a triangle and the light passes from one to the
    /// next, so nothing travels and it still says that work goes on.
    static func standing(at time: TimeInterval) -> [OrbitMoon] {
        (0..<moonCount).map { index in
            let share = Double(index) / Double(moonCount)
            let angle = share * 2 * .pi - .pi / 2
            let glow = (1 + cos((time / standingPeriod - share) * 2 * .pi)) / 2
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
/// style around it. Under Reduce Motion the moons stand still and brighten in turn. The motion
/// is `OrbitMotion`'s.
public struct OrbitIndicator: View {
    @Environment(\.controlSize) private var controlSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
        OrbitMotion(side: side, isStanding: reduceMotion)
            .frame(width: side, height: side)
            // `OrbitView` lets clicks through, which SwiftUI takes for a gap: without a shape of its
            // own, the indicator has no tooltip and a plain button around it can't be clicked.
            .contentShape(.rect)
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

// The backgrounds that change what the primary color is drawn as.
#Preview("Orbit on rows and tint") {
    @Previewable @State var selection: Int? = 1
    let row = HStack {
        Text("Session")
        Spacer()
        OrbitIndicator().controlSize(.mini)
        OrbitIndicator().controlSize(.small)
    }
    VStack(spacing: 0) {
        List(selection: $selection) {
            row.tag(0)
            row.tag(1)
            row.foregroundStyle(.secondary).tag(2)
        }
        .listStyle(.sidebar)
        Button {} label: { row }
            .buttonStyle(.borderedProminent)
            .padding()
    }
    .frame(width: 240, height: 200)
}
#endif
