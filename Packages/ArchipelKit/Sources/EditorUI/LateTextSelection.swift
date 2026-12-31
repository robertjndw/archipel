import SwiftUI

/// Delays making texts selectable until the view they are in is on screen.
///
/// SwiftUI adds an extra view for every selectable text, which takes nearly as long as the text itself.
/// Opening a chat builds a whole screen of them in the middle of the switch. With the delay the texts
/// show up sooner and become selectable one by one after the switch, before anyone gets to select them.
@MainActor
public final class TextSelectionDelay {
    private static let wait: Duration = .milliseconds(400)
    /// Between two texts, so that each gets its own frame.
    private static let step: Duration = .milliseconds(8)

    private let end = ContinuousClock.now + wait
    private var next: ContinuousClock.Instant

    public init() { next = end }

    /// If true, new texts are selectable from the start.
    var isOver: Bool { ContinuousClock.now >= end }

    func turn() async {
        let turn = max(next, .now)
        next = turn + Self.step
        try? await Task.sleep(until: turn)
    }
}

extension EnvironmentValues {
    /// Set by a view that shows many texts at once. Nil makes them selectable right away.
    @Entry public var textSelectionDelay: TextSelectionDelay?
}

struct LateTextSelection: ViewModifier {
    let isEnabled: Bool
    @Environment(\.textSelectionDelay) private var delay
    @State private var isTurn: Bool

    /// With `isGrowing` the text is selectable from the start. Switching later rebuilds the text, and a
    /// code block that is still streaming in would lose its colors for a moment.
    init(isEnabled: Bool, isGrowing: Bool = false) {
        self.isEnabled = isEnabled
        _isTurn = State(initialValue: isGrowing)
    }

    func body(content: Content) -> some View {
        if !isEnabled {
            content
        } else if isTurn || delay?.isOver ?? true {
            content
                .textSelection(.enabled)
                // Both versions look the same, so switching must not fade.
                .transition(.identity)
        } else {
            content
                .transition(.identity)
                .task {
                    await delay?.turn()
                    if !Task.isCancelled { isTurn = true }
                }
        }
    }
}
