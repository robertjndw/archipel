import RemoteKit
import SwiftUI
import UISupport

/// What stands between the user and a session on another machine.
enum RemoteSessionObstacle: Equatable {
    /// The connection is on its way back by itself.
    case reconnecting
    /// It has been gone for a while. Archipel goes on trying, and the user can hurry it.
    case unreachable(RemoteError)
    /// It only comes back once the user connects, for example because ssh asks for a password.
    case needsConnecting(RemoteError?)
    /// Remote Machines is off, and nothing connects.
    case turnedOff
    /// The machine isn't in the list any more.
    case removed
    /// Another Mac shows the session now.
    case openElsewhere

    init?(_ reach: MachineReach) {
        switch reach {
        case .connected: return nil
        case .connecting: self = .reconnecting
        case .retrying(let error): self = .unreachable(error)
        case .disconnected(let error): self = .needsConnecting(error)
        }
    }

    var error: RemoteError? {
        switch self {
        case .unreachable(let error): error
        case .needsConnecting(let error): error
        case .reconnecting, .turnedOff, .removed, .openElsewhere: nil
        }
    }

    /// More about it, where there is room.
    var details: String? {
        self == .removed ? String(localized: "Add it again with the same host in Settings to go on here.") : error?.localizedDescription
    }

    func text(machineName: String) -> String {
        switch self {
        case .reconnecting: String(localized: "Reconnecting…")
        case .unreachable: String(localized: "\(machineName) can't be reached")
        case .needsConnecting: String(localized: "\(machineName) isn't connected")
        case .turnedOff: String(localized: "Remote Machines is turned off")
        case .removed: String(localized: "The machine was removed from Archipel")
        case .openElsewhere: String(localized: "Open on another Mac")
        }
    }
}

/// What the user can do about an obstacle.
private struct RemoteSessionButton: View {
    let obstacle: RemoteSessionObstacle
    let connect: () -> Void
    var useHere: () -> Void = {}
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        switch obstacle {
        case .reconnecting: EmptyView()
        case .unreachable: Button("Try Now", action: connect)
        case .needsConnecting: Button("Connect", action: connect)
        case .turnedOff, .removed:
            Button("Open Settings…") {
                SettingsView.select(.features)
                openSettings()
            }
        case .openElsewhere: Button("Use Here", action: useHere)
        }
    }

    static func exists(for obstacle: RemoteSessionObstacle) -> Bool { obstacle != .reconnecting }
}

/// Fills the pane of a remote session that has not shown anything yet.
struct RemoteSessionPlaceholder: View {
    /// Nil while the session is being set up over a connection.
    let obstacle: RemoteSessionObstacle?
    let machineName: String
    let connect: () -> Void

    var body: some View {
        ZStack {
            if let obstacle, obstacle != .reconnecting {
                ContentUnavailableView {
                    Label(obstacle.text(machineName: machineName), systemImage: RemoteMachinesFeaturePreview.symbolName)
                } description: {
                    if let details = obstacle.details { Text(details) }
                } actions: {
                    RemoteSessionButton(obstacle: obstacle, connect: connect)
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .accessibilityIdentifier("remoteSession.connect")
                }
                .transition(.crossfade)
            } else {
                VStack(spacing: 12) {
                    OrbitIndicator()
                    Text("Connecting to \(machineName)…")
                        .foregroundStyle(.secondary)
                }
                .padding()
                .accessibilityElement(children: .combine)
                .transition(.crossfade)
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
                // Also with Reduce Motion: nothing moves, and a whole pane would dim in one frame.
                .animation(Motion.crossfade, value: shown == nil)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            if let shown {
                line(shown)
                    .padding(10)
                    .transition(reduceMotion ? .crossfade : .opacity)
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
        let last = shown.map(text)
        shown = obstacle
        // Only the reason may have changed.
        if let shown, text(for: shown) != last { AccessibilityNotification.Announcement(text(for: shown)).post() }
    }

    private func line(_ obstacle: RemoteSessionObstacle) -> some View {
        HStack(spacing: 8) {
            if obstacle == .reconnecting {
                OrbitIndicator()
                    .controlSize(.small)
                    .accessibilityHidden(true)
            }
            Text(text(for: obstacle))
                .accessibilityValue(obstacle.details ?? "")
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            RemoteSessionButton(obstacle: obstacle, connect: connect, useHere: useHere)
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .fixedSize()
        }
        .padding(.leading, 12)
        .padding(.trailing, RemoteSessionButton.exists(for: obstacle) ? 4 : 12)
        .frame(height: Chrome.controlHeight)
        .glassEffect(.regular, in: .capsule)
        .help(obstacle.details ?? "")
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remoteSession.state")
    }

    private func text(for obstacle: RemoteSessionObstacle) -> String { obstacle.text(machineName: machineName) }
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
        RemoteSessionPreview(obstacle: .unreachable(.timedOut))
        RemoteSessionPreview(obstacle: .needsConnecting(nil))
        RemoteSessionPreview(obstacle: .turnedOff)
        RemoteSessionPreview(obstacle: .removed)
        RemoteSessionPreview(obstacle: .needsConnecting(.hostKeyChanged(.preview)), machineName: "Entwicklungsrechner im Rechenzentrum Frankfurt am Main, Halle 4")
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
        RemoteSessionPlaceholder(obstacle: .reconnecting, machineName: "studio") {}
        Divider()
        RemoteSessionPlaceholder(obstacle: .needsConnecting(.needsAnswer), machineName: "studio") {}
        Divider()
        RemoteSessionPlaceholder(obstacle: .turnedOff, machineName: "studio") {}
        Divider()
        RemoteSessionPlaceholder(obstacle: .removed, machineName: "studio") {}
    }
    .frame(width: 600, height: 800)
    .background(.background)
}

#Preview("Nothing shown yet") { previewPlaceholders() }

#Preview("Nothing shown yet, dark") { previewPlaceholders().preferredColorScheme(.dark) }
#endif
