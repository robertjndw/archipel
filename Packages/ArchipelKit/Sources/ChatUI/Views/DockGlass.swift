import SwiftUI

/// The prototype of the dock's glass morphing: the cards above the composer grow out of its
/// glass and melt back into it. Off unless `defaults write <app> chatDockGlassMorph -bool YES`.
enum DockGlassMorph {
    static let defaultsKey = "chatDockGlassMorph"
    /// Read once per launch, so the dock never switches between its two view trees while open.
    static let isEnabledInDefaults = UserDefaults.standard.bool(forKey: defaultsKey)
    /// The container's merge distance, the dock's stack spacing. Shapes closer than this blend
    /// into one; at exactly the gap the resting surfaces stay apart, as in Apple's own sample,
    /// and only a card on its way in or out, which is closer to the composer, joins it.
    static let containerSpacing: CGFloat = 8
}

/// Which surface of the dock a glass shape is. The cards share one: a request taking another's
/// place reshapes the same glass instead of one card melting away while the next grows.
enum DockGlassID: Hashable, Sendable {
    case composer
    case ask
    case plan
}

extension EnvironmentValues {
    /// Whether the dock morphs its glass. Previews set it to try the morph without the flag.
    @Entry var chatDockGlassMorph = DockGlassMorph.isEnabledInDefaults
    /// The namespace of the dock's glass container, set only inside it. Without it the dock's
    /// surfaces draw their glass as they always have.
    @Entry var chatDockGlassNamespace: Namespace.ID?
}

/// The glass of a surface in the dock: plain glass, or, inside the dock's container, glass that
/// takes part in its morph.
private struct DockGlass<S: Shape>: ViewModifier {
    let id: DockGlassID
    let glass: Glass
    let shape: S

    @Environment(\.chatDockGlassNamespace) private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if let namespace {
            // A container of its own for the glass inside the surface, its prominent buttons for
            // one. Left to the dock's container they would sit on the card's glass, closer than
            // the merge distance, and run into it. Spacing 0 so neighbouring buttons stay apart.
            GlassEffectContainer(spacing: 0) { content }
                .glassEffect(glass, in: shape)
                .glassEffectID(id, in: namespace)
                .glassEffectTransition(reduceMotion ? .materialize : .matchedGeometry)
        } else {
            content.glassEffect(glass, in: shape)
        }
    }
}

extension View {
    /// Glass for a surface of the dock; see `DockGlass`.
    func dockGlass(_ id: DockGlassID, _ glass: Glass = .regular, in shape: some Shape) -> some View {
        modifier(DockGlass(id: id, glass: glass, shape: shape))
    }
}
