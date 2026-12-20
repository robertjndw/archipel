import GitKit
import SwiftUI
import UISupport

/// Green for passed, red for failed. Running checks leave a gap, so the ring closes as they finish.
struct PullRequestRing: View {
    let overview: PullRequestOverview
    /// Bumped when the checks pass or the pull request merges while on screen.
    @State private var celebrations = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let side: CGFloat = 30
    private static let lineWidth: CGFloat = 3.5

    var body: some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: Self.lineWidth)
            ForEach(Array(arcs.enumerated()), id: \.offset) { _, arc in
                RingArc(from: arc.from, to: arc.to)
                    .stroke(arc.color, style: StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round))
                    // Round caps draw a dot even for an empty arc.
                    .opacity(arc.to > arc.from ? 1 : 0)
            }
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(color)
                    .id(symbol)
                    .transition(symbolTransition)
            }
        }
        .padding(Self.lineWidth / 2)
        .frame(width: Self.side, height: Self.side)
        .keyframeAnimator(initialValue: 1, trigger: celebrations) { ring, scale in
            ring.scaleEffect(scale)
        } keyframes: { _ in
            // Wait for the ring to close.
            LinearKeyframe(1, duration: 0.3)
            SpringKeyframe(1.12, duration: 0.18)
            SpringKeyframe(1, duration: 0.5, spring: .bouncy)
        }
        .background { ripple }
        .animation(reduceMotion ? nil : .spring(duration: 0.6, bounce: 0.1), value: overview)
        .onChange(of: overview.phase) { old, new in
            // Conflicts that clear into no checks get no celebration: without checks the ring has
            // no checkmark to land on, and only its symbol would vanish.
            let finished = new == .passing && [.running, .failing, .conflicts].contains(old) || new == .merged
            if finished, !reduceMotion { celebrations += 1 }
        }
        // The title next to it says the same.
        .accessibilityHidden(true)
    }

    private var ripple: some View {
        Circle()
            .stroke(color, lineWidth: 1.5)
            .keyframeAnimator(initialValue: Ripple.gone, trigger: celebrations) { wave, value in
                wave
                    .scaleEffect(value.scale)
                    .opacity(value.opacity)
            } keyframes: { _ in
                KeyframeTrack(\.scale) {
                    LinearKeyframe(1, duration: 0.4)
                    LinearKeyframe(1.5, duration: 0.6, timingCurve: .easeOut)
                }
                KeyframeTrack(\.opacity) {
                    LinearKeyframe(0, duration: 0.4)
                    LinearKeyframe(0.5, duration: 0.02)
                    // Faded out before it reaches the title.
                    LinearKeyframe(0, duration: 0.45, timingCurve: .easeOut)
                }
            }
    }

    private struct Ripple {
        var scale: CGFloat
        var opacity: Double

        static let gone = Ripple(scale: 1, opacity: 0)
    }

    private var symbolTransition: AnyTransition {
        reduceMotion ? .opacity : .asymmetric(
            insertion: AnyTransition(.symbolEffect(.drawOn)), removal: .opacity.animation(Motion.hover)
        )
    }

    private var symbol: String? {
        switch overview.phase {
        case .noChecks, .running: nil
        case .conflicts: "exclamationmark"
        case .failing, .closed: "xmark"
        case .passing: "checkmark"
        case .merged: "arrow.triangle.merge"
        }
    }

    private var color: Color {
        switch overview.phase {
        case .noChecks, .running, .closed: .secondary
        case .conflicts: .orange
        case .failing: .red
        case .passing: .green
        case .merged: .purple
        }
    }

    private struct Arc {
        var from: Double
        var to: Double
        var color: Color
    }

    /// Always two arcs in the same order, so they animate instead of being replaced.
    private var arcs: [Arc] {
        switch overview.phase {
        case .noChecks, .closed: return [Arc(from: 0, to: 0, color: color), Arc(from: 1, to: 1, color: color)]
        case .merged: return [Arc(from: 0, to: 1, color: color), Arc(from: 1, to: 1, color: color)]
        // The checks still show around a conflict, but a pull request without any has nothing
        // to divide.
        case .conflicts where overview.total == 0: return [Arc(from: 0, to: 0, color: color), Arc(from: 1, to: 1, color: color)]
        case .conflicts, .running, .failing, .passing: break
        }
        let passed = Double(overview.passed) / Double(overview.total)
        let failed = Double(overview.failed) / Double(overview.total)
        return [
            Self.inset(from: 0, to: passed, color: .green),
            Self.inset(from: passed, to: passed + failed, color: .red),
        ]
    }

    /// Shortens an arc by its round caps and half a gap so neighbours don't touch. Arcs too short
    /// for that become a dot.
    private static func inset(from: Double, to: Double, color: Color) -> Arc {
        guard to > from, to - from < 1 else { return Arc(from: from, to: to, color: color) }
        let end = Double((lineWidth / 2 + 1) / (.pi * (side - lineWidth)))
        guard to - from > 2 * end else {
            let middle = (from + to) / 2
            return Arc(from: middle - 0.001, to: middle + 0.001, color: color)
        }
        return Arc(from: from + end, to: to - end, color: color)
    }
}

/// Part of a circle, in fractions of a turn clockwise from the top.
private struct RingArc: Shape {
    var from: Double
    var to: Double

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(from, to) }
        set { (from, to) = (newValue.first, newValue.second) }
    }

    func path(in rect: CGRect) -> Path {
        Path { path in
            path.addArc(
                center: CGPoint(x: rect.midX, y: rect.midY), radius: min(rect.width, rect.height) / 2,
                startAngle: .degrees(from * 360 - 90), endAngle: .degrees(to * 360 - 90), clockwise: false
            )
        }
    }
}

/// The ring with its title and counts. Clicking it shows or hides the finished checks.
struct PullRequestStatusLine: View {
    let overview: PullRequestOverview
    @Binding var showsSettled: Bool
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var canExpand: Bool { !overview.settled.isEmpty }

    var body: some View {
        Button {
            withAnimation(reduceMotion ? nil : Motion.disclosure) { showsSettled.toggle() }
        } label: {
            HStack(spacing: 10) {
                PullRequestRing(overview: overview)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: overview.title)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let detail = overview.detail {
                        HStack(spacing: 4) {
                            Text(verbatim: detail)
                                .monospacedDigit()
                                .lineLimit(1)
                            if canExpand {
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .rotationEffect(.degrees(showsSettled ? 90 : 0))
                                    // Mouse clicks skip the button's withAnimation.
                                    .animation(reduceMotion ? nil : Motion.disclosure, value: showsSettled)
                                    .opacity(isHovered || showsSettled ? 1 : 0.55)
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                }
                .contentTransition(reduceMotion ? .interpolate : .numericText())
                .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: overview)
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .allowsHitTesting(canExpand)
        .onHover { hovering in withAnimation(reduceMotion ? nil : Motion.hover) { isHovered = hovering } }
        .help(canExpand ? (showsSettled ? Text("Hide finished checks") : Text("Show finished checks")) : Text(verbatim: ""))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("pullRequest.status")
    }
}

#if DEBUG
// Plays a run from its first check to the merge, after its conflicts are resolved.
#Preview("Ring, Live") {
    @Previewable @State var step = 0
    let steps = PreviewSamples.liveRun
    PullRequestStatusLine(overview: PullRequestOverview(steps[step % steps.count]), showsSettled: .constant(false))
        .padding()
        .frame(width: 300)
        .background(Color.inspectorBackground)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                step += 1
            }
        }
}
#endif
