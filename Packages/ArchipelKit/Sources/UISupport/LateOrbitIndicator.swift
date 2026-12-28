import SwiftUI

/// An `OrbitIndicator` that waits before it shows. What comes from another machine is usually there
/// within a round trip, and an indicator for that long only flickers.
public struct LateOrbitIndicator: View {
    private let delay: Duration
    @State private var isShown = false

    public init(after delay: Duration = .milliseconds(500)) {
        self.delay = delay
    }

    public var body: some View {
        OrbitIndicator()
            .opacity(isShown ? 1 : 0)
            .accessibilityHidden(!isShown)
            .task {
                try? await Task.sleep(for: delay)
                if !Task.isCancelled { isShown = true }
            }
    }
}
