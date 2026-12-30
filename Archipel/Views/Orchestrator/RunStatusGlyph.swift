import ArchipelCore
import SwiftUI
import UISupport

/// The state of a row in the run's outline, or of the run as a whole in its header.
///
/// Working, needing the user and failing look as they do in `StatusGlyph`, which the run's tab shows
/// right above its header. Done is a green check here rather than that one's quiet gray, since in a
/// list of tasks it is what you look for. One symbol gives way to the next with the system's replace
/// transition, and arriving at done it bounces once, like a tab's icon when its session finishes.
struct RunStatusGlyph: View {
    let status: RunItemStatus?
    /// Shown for a row whose state needs no glyph of its own, such as the planner once it is done.
    var restingSymbol: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var finishBounce = 0

    var body: some View {
        ZStack {
            if status == .working {
                OrbitIndicator()
                    .controlSize(.small)
                    .transition(reduceMotion ? .crossfade : .opacity)
            } else {
                Image(systemName: symbol)
                    .symbolRenderingMode(looksLikeSession ? .monochrome : .hierarchical)
                    .foregroundStyle(style)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    .symbolEffect(.bounce, options: .nonRepeating, value: finishBounce)
                    // Opacity only: scaling a spinner by a fractional amount crashes AppKit's
                    // layout, see `statusGlowLanding`.
                    .transition(reduceMotion ? .crossfade : .opacity)
            }
        }
        .frame(width: 18)
        .animation(reduceMotion ? nil : Motion.status, value: status)
        // The header moves between resting symbols with no state, such as Your turn to Stopped.
        // That swap needs an animation of its own to get the replace effect.
        .animation(reduceMotion ? nil : Motion.status, value: restingSymbol)
        .onChange(of: status) { old, new in
            if new == .done, old != .done, !reduceMotion { finishBounce += 1 }
        }
        .accessibilityHidden(true)
    }

    private var looksLikeSession: Bool {
        switch status {
        case .needsUser, .failed: true
        default: false
        }
    }

    private var symbol: String {
        switch status {
        case .queued: "circle"
        case .working: "circle"
        case .needsUser(let reason): reason.symbolName
        case .done: restingSymbol ?? "checkmark.circle.fill"
        case .failed: StatusGlyph.failedSymbol
        case .blocked: "questionmark.circle.fill"
        case .interrupted: "pause.circle"
        case nil: restingSymbol ?? "circle"
        }
    }

    private var style: AnyShapeStyle {
        switch status {
        case .needsUser, .blocked: AnyShapeStyle(.orange)
        case .failed: AnyShapeStyle(.red)
        case .done where restingSymbol == nil: AnyShapeStyle(.green)
        // Queued rows recede, but with Increase Contrast an empty circle on tertiary disappears.
        case .queued: contrast == .increased ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary)
        default: AnyShapeStyle(.secondary)
        }
    }
}

#if DEBUG
#Preview("Glyphs") {
    let states: [RunItemStatus?] = [.queued, .working, .needsUser(.permission), .needsUser(.question), .done, .failed, .blocked, .interrupted, nil]
    VStack(alignment: .leading, spacing: 8) {
        ForEach(Array(states.enumerated()), id: \.offset) { _, status in
            HStack {
                RunStatusGlyph(status: status, restingSymbol: status == nil ? "arrow.triangle.2.circlepath" : nil)
                Text(status?.word ?? "no state")
            }
        }
    }
    .padding()
}
#endif
