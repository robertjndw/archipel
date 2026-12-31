import SwiftUI

/// The few curves the app and its packages share, so the same kind of movement feels the same
/// everywhere.
public enum Motion {
    /// A selection pill sliding between items. A slight bounce so it settles onto the new item.
    public static let selection = Animation.spring(duration: 0.35, bounce: 0.15)
    /// Hover highlights and the reveal of hover-only controls.
    public static let hover = Animation.easeOut(duration: hoverDuration)
    /// The hover timing for AppKit animations that should feel like it, such as a row fading.
    public static let hoverDuration: TimeInterval = 0.15
    /// One view handing its place to another, such as the sidebar's list when the Needs Me filter
    /// turns on.
    public static let crossfade = Animation.easeInOut(duration: crossfadeDuration)
    /// For what has to wait until the old view is gone.
    public static let crossfadeDuration: TimeInterval = 0.2
    /// The island switcher's labels. Matches the spring the sidebar strip uses for a shortcut or a
    /// click (same response and damping), so the labels and the lists arrive together.
    public static let page = Animation.spring(duration: 0.25, bounce: 0.1)
    /// A session's status glyph, a badge or a small symbol changing. One curve for all of them, so
    /// a session's glyphs in the sidebar and in its tab move together.
    public static let status = Animation.snappy(duration: 0.2)
    /// Words or numbers changing in place, such as a button that now offers the next step.
    public static let change = Animation.smooth(duration: 0.25)
    /// Scrolling to a place the reader asked for.
    public static let scroll = Animation.snappy(duration: 0.3)
    /// A panel appearing over the window: the command palette and the tab switcher. With Reduce
    /// Motion they only fade, and faster.
    public static func panel(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.12) : .smooth(duration: 0.22)
    }
    /// The same panel closing. Faster, because it covers what was just picked.
    public static let panelExit = Animation.easeOut(duration: 0.12)
    /// A worktree leaving for the archive or coming back, and the notice about it. Slower than a
    /// disclosure, or the row is gone before you notice which one it was.
    public static let archive = Animation.smooth(duration: 0.35)
    /// Expanding and collapsing a section in place.
    public static let disclosure = Animation.snappy(duration: disclosureDuration)
    /// The disclosure timing for AppKit animations that arrive with an expanding section, such as
    /// a dropped project header fading in.
    public static let disclosureDuration: TimeInterval = 0.2
    /// Sidebar rows sliding apart to leave room for a dragged project. Core Animation takes plain
    /// numbers, so this is not an `Animation`.
    public static let makeRoom: (duration: TimeInterval, bounce: CGFloat) = (0.32, 0.12)
    /// The sidebar scrolling a dropped project into view.
    public static let revealScrollDuration: TimeInterval = 0.25
}

/// Transition for the part of a row that opens in place: it fades and is clipped at an edge that
/// travels with the rows below it. A plain fade leaves it fully drawn while those rows slide over
/// it, so text overlaps for the length of the animation.
///
/// The edge follows the transaction's animation, and so do the rows below, which is what keeps
/// the two together: animate the change that removes the view, not the transition.
private struct DisclosureReveal: ViewModifier {
    let share: CGFloat

    func body(content: Content) -> some View {
        content
            .clipShape(TopSlice(share: share))
            .opacity(share)
    }
}

/// The top `share` of a rectangle. A shape of its own rather than a scaled `Rectangle`: that one
/// ran a frame or two behind the layout it was meant to follow (macOS 27.2).
private struct TopSlice: Shape {
    var share: CGFloat

    var animatableData: CGFloat {
        get { share }
        set { share = newValue }
    }

    func path(in rect: CGRect) -> Path {
        // Wider than the content so things that reach past its sides, like a hover fill, are only
        // clipped at the bottom edge.
        Path(CGRect(x: rect.minX - 100, y: rect.minY, width: rect.width + 200, height: rect.height * max(0, share)))
    }
}

/// `DisclosureReveal` for a stack pinned at its bottom, such as a card docked above a composer:
/// opening a part of it pushes what is above upward and leaves what is below in place, so the
/// part is clipped at its top edge, which rises with the content above it.
private struct RisingDisclosureReveal: ViewModifier {
    let share: CGFloat

    func body(content: Content) -> some View {
        content
            .clipShape(BottomSlice(share: share))
            .opacity(share)
    }
}

/// The bottom `share` of a rectangle; the mirror of `TopSlice`.
private struct BottomSlice: Shape {
    var share: CGFloat

    var animatableData: CGFloat {
        get { share }
        set { share = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let height = rect.height * max(0, share)
        return Path(CGRect(x: rect.minX - 100, y: rect.maxY - height, width: rect.width + 200, height: height))
    }
}

public extension AnyTransition {
    /// What a transition that moves becomes with Reduce Motion. The change around it then has no
    /// animation, so that nothing travels, and a plain `.opacity` would cut: a transition without
    /// an animated transaction only plays when it brings its own.
    static var crossfade: AnyTransition { .opacity.animation(Motion.crossfade) }

    /// `crossfade` for something in a row or a stack. It leaves at once, because its neighbours
    /// take its place at once and would be drawn over it while it fades.
    static var fadeIn: AnyTransition { .asymmetric(insertion: .crossfade, removal: .identity) }

    /// Transition for the part of a row that opens in place; see `DisclosureReveal`.
    static var disclosure: AnyTransition {
        .modifier(active: DisclosureReveal(share: 0), identity: DisclosureReveal(share: 1))
    }

    /// Transition for the part of a bottom-pinned stack that opens in place; see
    /// `RisingDisclosureReveal`. Where the content below moves down instead, use `disclosure`.
    static var risingDisclosure: AnyTransition {
        .modifier(active: RisingDisclosureReveal(share: 0), identity: RisingDisclosureReveal(share: 1))
    }
}

public extension View {
    /// `.animation(_:value:)`, off under Reduce Motion.
    func motion(_ animation: Animation, value: some Equatable) -> some View {
        modifier(StillUnderReduceMotion(animation: animation, value: value))
    }

    /// `.transition(_:)` that takes `reduced` in its place under Reduce Motion: `.fadeIn` for
    /// something in a row or a stack, `.crossfade` for something laid over the rest. Both bring
    /// their own animation, so they play although `motion(_:value:)` around them does not.
    func motionTransition(_ transition: AnyTransition, reduced: AnyTransition) -> some View {
        modifier(ReducedTransition(standard: transition, reduced: reduced))
    }
}

private struct StillUnderReduceMotion<Value: Equatable>: ViewModifier {
    let animation: Animation
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : animation, value: value)
    }
}

private struct ReducedTransition: ViewModifier {
    let standard: AnyTransition
    let reduced: AnyTransition
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.transition(reduceMotion ? reduced : standard)
    }
}
