import AppKit
import SwiftUI

/// Keeps a card that just replaced another from taking clicks for a moment. Otherwise the second click of
/// a double click on Allow would approve a request nobody has read.
struct AskTurnover: Equatable {
    /// The request whose card takes no clicks yet.
    private(set) var fresh: AskSettling.Ask?
    private var lastLeft: ContinuousClock.Instant?

    /// At least the system's double click interval.
    @MainActor static var delay: Duration { max(AskSettling.delay, .seconds(NSEvent.doubleClickInterval)) }

    mutating func change(from old: AskSettling.Ask?, to new: AskSettling.Ask?, within delay: Duration, at now: ContinuousClock.Instant = .now) {
        // There can be a short gap between one request and the next.
        let followsAnother = old != nil || lastLeft.map { $0.duration(to: now) < delay } == true
        fresh = followsAnother ? new : nil
        lastLeft = new == nil ? now : nil
    }

    mutating func settle() { fresh = nil }
}

extension View {
    /// Updates `turnover` when the request in the dock changes. The card has to ignore clicks itself while
    /// its request is `turnover.fresh`.
    func tracksTurnover(of ask: AskSettling.Ask?, in turnover: Binding<AskTurnover>) -> some View {
        onChange(of: ask) { old, new in turnover.wrappedValue.change(from: old, to: new, within: AskTurnover.delay) }
            .task(id: turnover.wrappedValue.fresh) {
                guard turnover.wrappedValue.fresh != nil else { return }
                try? await Task.sleep(for: AskTurnover.delay)
                if !Task.isCancelled { turnover.wrappedValue.settle() }
            }
    }
}
