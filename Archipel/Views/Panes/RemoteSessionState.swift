import RemoteKit
import SwiftUI
import UISupport

/// What stands between the user and a session on another machine.
enum RemoteSessionObstacle: Equatable {
    /// The connection is on its way back by itself.
    case reconnecting
    /// It only comes back once the user connects, for example because ssh asks for a password.
    case needsConnecting
    /// Another Mac shows the session now.
    case openElsewhere

    /// What a connection in `phase` puts in the way.
    init?(_ phase: RemoteMachine.Phase) {
        switch phase {
        case .connected: return nil
        case .connecting, .installing, .waiting: self = .reconnecting
        case .idle, .failed: self = .needsConnecting
        }
    }
}

/// Fills the pane of a remote session that has not shown anything yet.
struct RemoteSessionPlaceholder: View {
    let machineName: String
    /// Nil while connecting. Otherwise why it takes the user, with a button.
    var failure: String?
    let connect: () -> Void

    var body: some View {
        Group {
            if let failure {
                ContentUnavailableView {
                    Label("\(machineName) isn't connected", systemImage: RemoteMachinesFeaturePreview.symbolName)
                } description: {
                    Text(failure)
                } actions: {
                    Button("Connect", action: connect)
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .accessibilityIdentifier("remoteSession.connect")
                }
            } else {
                VStack(spacing: 12) {
                    OrbitIndicator()
                    Text("Connecting to \(machineName)…")
                        .foregroundStyle(.secondary)
                }
                .padding()
                .accessibilityElement(children: .combine)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("remoteSession.placeholder")
    }
}

/// Lies over a terminal whose session can't be reached: the last screen stays readable, a little
/// dimmed, with one line in the corner. The terminal ignores opacity, so the dimming is a layer of
/// its own background color.
struct RemoteSessionOverlay: View {
    /// Nil while all is well.
    let obstacle: RemoteSessionObstacle?
    let machineName: String
    /// Nil over a chat, which still takes a prompt while its machine is away. The line is at the top
    /// there, clear of the composer.
    let background: Color?
    let connect: () -> Void
    let useHere: () -> Void
    /// Only previews change it.
    var grace = MachinePresence.grace

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: RemoteSessionObstacle?

    var body: some View {
        ZStack(alignment: background == nil ? .top : .bottomTrailing) {
            // The text under it can still be selected and scrolled.
            (background ?? .clear)
                .opacity(shown == nil ? 0 : 0.4)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            if let shown {
                line(shown)
                    .padding(10)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : Motion.crossfade, value: shown)
        .task(id: obstacle) { await show() }
    }

    /// A connection that is right back was never gone. What waits for the user shows at once.
    private func show() async {
        if obstacle == .reconnecting, shown == nil {
            guard (try? await Task.sleep(for: grace)) != nil else { return }
        }
        shown = obstacle
        if let shown { AccessibilityNotification.Announcement(text(for: shown)).post() }
    }

    private func line(_ obstacle: RemoteSessionObstacle) -> some View {
        HStack(spacing: 8) {
            if obstacle == .reconnecting {
                OrbitIndicator()
                    .controlSize(.small)
                    .accessibilityHidden(true)
            }
            Text(text(for: obstacle))
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            switch obstacle {
            case .reconnecting: EmptyView()
            case .needsConnecting: button("Connect", action: connect)
            case .openElsewhere: button("Use Here", action: useHere)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, obstacle == .reconnecting ? 12 : 4)
        .frame(height: Chrome.controlHeight)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remoteSession.state")
    }

    private func button(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .fixedSize()
    }

    private func text(for obstacle: RemoteSessionObstacle) -> String {
        switch obstacle {
        case .reconnecting: String(localized: "Reconnecting…")
        case .needsConnecting: String(localized: "\(machineName) isn't connected")
        case .openElsewhere: String(localized: "Open on another Mac")
        }
    }
}

#if DEBUG
private struct RemoteSessionPreview: View {
    let obstacle: RemoteSessionObstacle?
    var machineName = "studio"

    var body: some View {
        let background = Color(red: 0.11, green: 0.12, blue: 0.14)
        Text(verbatim: "alex@studio:~/code/orbit$ npm test\n\n  sync engine\n    ok  resumes after a lost connection\n    ok  keeps the order of edits\n\n  42 passing (3s)\n\nalex@studio:~/code/orbit$ ")
            .font(.system(size: 12, design: .monospaced))
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(background)
            .overlay {
                RemoteSessionOverlay(obstacle: obstacle, machineName: machineName, background: background, connect: {}, useHere: {}, grace: .zero)
            }
            .environment(\.colorScheme, .dark)
            .frame(width: 520, height: 200)
    }
}

#Preview("Over a terminal") {
    VStack(spacing: 8) {
        RemoteSessionPreview(obstacle: nil)
        RemoteSessionPreview(obstacle: .reconnecting)
        RemoteSessionPreview(obstacle: .needsConnecting)
        RemoteSessionPreview(obstacle: .needsConnecting, machineName: "Entwicklungsrechner im Rechenzentrum Frankfurt am Main, Halle 4")
        RemoteSessionPreview(obstacle: .openElsewhere)
    }
}

#Preview("Over a light terminal") {
    Text(verbatim: "alex@studio:~/code/orbit$ npm test")
        .font(.system(size: 12, design: .monospaced))
        .padding(10)
        .frame(width: 520, height: 160, alignment: .topLeading)
        .background(.white)
        .overlay {
            RemoteSessionOverlay(obstacle: .openElsewhere, machineName: "studio", background: .white, connect: {}, useHere: {}, grace: .zero)
        }
        .environment(\.colorScheme, .light)
}

private func previewPlaceholders() -> some View {
    VStack(spacing: 0) {
        RemoteSessionPlaceholder(machineName: "studio") {}
        Divider()
        RemoteSessionPlaceholder(machineName: "studio", failure: "ssh needs something from you to reconnect, such as a password.") {}
    }
    .frame(width: 600, height: 480)
    .background(.background)
}

#Preview("Nothing shown yet") { previewPlaceholders() }

#Preview("Nothing shown yet, dark") { previewPlaceholders().preferredColorScheme(.dark) }
#endif
