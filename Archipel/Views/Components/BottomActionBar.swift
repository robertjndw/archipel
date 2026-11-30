import SwiftUI

/// A line under a pane's content that says what state it is in and offers what to do about it: a
/// session that ended, a run waiting for a decision. One hairline above and no fill of its own, so
/// it reads as the bottom of the content it belongs to.
struct BottomActionBar<Actions: View>: View {
    private let message: String
    private let systemImage: String
    private let actions: Actions

    init(_ message: String, systemImage: String, @ViewBuilder actions: () -> Actions) {
        self.message = message
        self.systemImage = systemImage
        self.actions = actions()
    }

    var body: some View {
        HStack(spacing: 12) {
            Label(message, systemImage: systemImage)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
            actions
                // Regular-size glass buttons are rounded rectangles; the app's other glass buttons are
                // large, which makes them capsules.
                .buttonBorderShape(.capsule)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .overlay(alignment: .top) { Divider() }
    }
}

#if DEBUG
#Preview("Ended") {
    BottomActionBar("This session has ended.", systemImage: "stop.circle") {
        Button("Close", systemImage: "xmark") {}
            .buttonStyle(.glass)
        Button("Restart", systemImage: "arrow.clockwise") {}
            .buttonStyle(.glassProminent)
    }
    .frame(width: 560)
}
#endif
