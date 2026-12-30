import SwiftUI

/// An `OrbitIndicator` that waits before it fades in. What comes from another machine or the
/// network is usually there within a round trip, and an indicator for that long only flickers.
public struct LateOrbitIndicator: View {
    private let label: LocalizedStringKey
    private let delay: Duration
    @State private var isShown = false

    /// `label` is what VoiceOver reads.
    public init(_ label: LocalizedStringKey = "In progress", after delay: Duration = .milliseconds(500)) {
        self.label = label
        self.delay = delay
    }

    public var body: some View {
        OrbitIndicator()
            .opacity(isShown ? 1 : 0)
            .accessibilityLabel(label)
            .accessibilityHidden(!isShown)
            .task {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                withAnimation(Motion.crossfade) { isShown = true }
            }
    }
}
