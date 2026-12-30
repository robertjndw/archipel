import SwiftUI

/// Counts what arrived, for an effect that plays whenever its value changes. Keyed on a count of
/// what is waiting, such an effect also plays when something is dealt with, as if more had come.
struct Arrivals: Equatable {
    private(set) var plays = 0

    mutating func countChanged(from old: Int, to new: Int) {
        if new > old { plays += 1 }
    }
}

extension View {
    /// Bounces the symbols in this view once when `count` goes up, and never when it goes down.
    public func bounceOnArrival(of count: Int) -> some View {
        modifier(ArrivalBounce(count: count))
    }
}

private struct ArrivalBounce: ViewModifier {
    let count: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var arrivals = Arrivals()

    func body(content: Content) -> some View {
        content
            .symbolEffect(.bounce, options: .nonRepeating, value: arrivals.plays)
            .onChange(of: count) { old, new in
                if !reduceMotion { arrivals.countChanged(from: old, to: new) }
            }
    }
}
