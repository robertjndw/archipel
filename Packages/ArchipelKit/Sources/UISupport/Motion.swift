import SwiftUI

/// The few curves the app's chrome shares, so the same kind of movement feels the same everywhere.
/// The app target cannot import UISupport without a project change, so it keeps a twin of this
/// enum in Chrome.swift; keep the values in step.
public enum Motion {
    /// A selection pill sliding between items. A slight bounce so it settles onto the new item.
    public static let selection = Animation.spring(duration: 0.35, bounce: 0.15)
    /// Hover highlights and the reveal of hover-only controls.
    public static let hover = Animation.easeOut(duration: hoverDuration)
    /// The hover timing for AppKit animations that should feel like it, such as a row fading.
    public static let hoverDuration: TimeInterval = 0.15
    /// Expanding and collapsing a section in place.
    public static let disclosure = Animation.snappy(duration: disclosureDuration)
    /// The disclosure timing for AppKit animations that arrive with an expanding section, such as
    /// a dropped project header fading in.
    public static let disclosureDuration: TimeInterval = 0.2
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
