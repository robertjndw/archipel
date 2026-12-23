import RemoteKit
import SwiftUI

/// The machine symbol beside a project's name, struck through while the machine is out of reach.
struct MachineGlyph: View {
    let isAway: Bool

    var body: some View {
        Image(systemName: RemoteMachinesFeaturePreview.symbolName)
            // SF Symbols has no slashed variant of it.
            .mask {
                Rectangle()
                    .padding(-2)
                    .overlay {
                        if isAway { Slash().stroke(style: StrokeStyle(lineWidth: 2.6)).blendMode(.destinationOut) }
                    }
                    .compositingGroup()
            }
            .overlay {
                if isAway { Slash().stroke(style: StrokeStyle(lineWidth: 1, lineCap: .round)) }
            }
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
    /// Shows what ssh asks about a machine the user connects to from this window.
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
                ConnectMachineSheet(name: machine.name, connection: store.connection(to: machine))
            }
    }

    private var asking: Machine? {
        guard let id = window.connectingMachineID, let connection = store.connections[id],
              let machine = store.machines.first(where: { $0.id == id })
        else { return nil }
        if connection.asked != nil { return machine }
        // Stays between two questions.
        guard window.machineAsking?.id == id else { return nil }
        switch connection.phase {
        case .connecting, .installing: return machine
        case .idle, .connected, .waiting, .failed: return nil
        }
    }
}
