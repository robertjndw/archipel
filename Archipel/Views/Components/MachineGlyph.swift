import RemoteKit
import SwiftUI
import UISupport

/// The machine symbol beside a project's name, struck through while the machine is out of reach.
struct MachineGlyph: View {
    let isAway: Bool

    var body: some View {
        // Always there and drawn from one end, as the system's own symbols get their slash. Hidden as
        // well while nothing of it is drawn: a round cap leaves a dot even on a line without length.
        let slash = Slash().trim(from: 0, to: isAway ? 1 : 0)
        Image(systemName: RemoteMachinesFeaturePreview.symbolName)
            // SF Symbols has no slashed variant of it.
            .mask {
                Rectangle()
                    .padding(-2)
                    .overlay {
                        slash.stroke(style: StrokeStyle(lineWidth: 2.6))
                            .opacity(isAway ? 1 : 0)
                            .blendMode(.destinationOut)
                    }
                    .compositingGroup()
            }
            .overlay {
                slash.stroke(style: StrokeStyle(lineWidth: 1, lineCap: .round))
                    .opacity(isAway ? 1 : 0)
            }
            .motion(Motion.status, value: isAway)
    }

    private nonisolated struct Slash: Shape {
        func path(in rect: CGRect) -> Path {
            // A square around the middle, so the slash has the same slant as those of the system.
            let half = min(rect.width, rect.height) / 2 + 1
            return Path { path in
                path.move(to: CGPoint(x: rect.midX - half, y: rect.midY - half))
                path.addLine(to: CGPoint(x: rect.midX + half, y: rect.midY + half))
            }
        }
    }
}

/// Feeds the window's `MachinePresence`. A view of its own, so that a connection that changes its
/// phase every second does not render the sidebar each time.
struct MachinePresenceTracker: View {
    let presence: MachinePresence
    let store: RemoteMachineStore

    var body: some View {
        Color.clear
            .onChange(of: phases, initial: true) { presence.update(phases) }
            .accessibilityHidden(true)
    }

    private var phases: [Machine.ID: RemoteMachine.Phase] {
        Dictionary(uniqueKeysWithValues: store.machines.map { ($0.id, store.phase(of: $0.id)) })
    }
}

extension View {
    /// Shows what ssh asks about a machine the user connects to from this window, and why it failed.
    func machineQuestions(window: WindowModel, store: RemoteMachineStore) -> some View {
        modifier(MachineQuestions(window: window, store: store))
    }
}

private struct MachineQuestions: ViewModifier {
    @Bindable var window: WindowModel
    let store: RemoteMachineStore

    func body(content: Content) -> some View {
        content
            .onChange(of: asking) { window.machineAsking = asking }
            .sheet(item: $window.machineAsking) { machine in
                let connection = store.connection(to: machine)
                let isExplainedElsewhere = connection.origin == .window(window.id, reportsFailure: false)
                ConnectMachineSheet(name: machine.name, connection: connection, tryAgain: isExplainedElsewhere ? nil : { window.connect(to: machine) })
            }
    }

    private var asking: Machine? {
        store.machines.first { machine in
            guard let connection = store.connections[machine.id], case .window(window.id, let reportsFailure) = connection.origin else { return false }
            if connection.asked != nil { return true }
            return switch connection.reach {
            // Stays between two questions, and while it is tried again.
            case .connecting: window.machineAsking?.id == machine.id
            case .retrying, .disconnected: reportsFailure && connection.reach.error != nil
            case .connected: false
            }
        }
    }
}
