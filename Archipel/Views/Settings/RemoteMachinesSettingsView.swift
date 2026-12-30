import RemoteKit
import SwiftUI
import UISupport

/// The machines Archipel can connect to, shown from the Remote Machines card in Features. Opening
/// it connects nothing.
struct RemoteMachinesSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var sheet: SheetTarget?

    private enum SheetTarget: Identifiable {
        case add
        case edit(Machine)
        case addresses(Machine)
        case remove(Machine)
        case question(Machine)

        var id: String {
            switch self {
            case .add: "add"
            case .edit(let machine): "edit-\(machine.id)"
            case .addresses(let machine): "addresses-\(machine.id)"
            case .remove(let machine): "remove-\(machine.id)"
            case .question(let machine): "question-\(machine.id)"
            }
        }
    }

    var body: some View {
        let store = model.remoteMachines
        Form {
            Section {
                if store.machines.isEmpty {
                    MachinesEmptyState()
                }
                ForEach(store.machines) { machine in
                    MachineRow(
                        machine: machine, phase: store.phase(of: machine.id), reach: store.reach(of: machine.id),
                        connect: { store.connect(machine) },
                        disconnect: { store.disconnect(machine.id) },
                        edit: { sheet = .edit(machine) },
                        showAddresses: { sheet = .addresses(machine) },
                        remove: { sheet = .remove(machine) }
                    )
                }
                Button("Add Machine…", systemImage: "plus") { sheet = .add }
                    .accessibilityIdentifier("settings.remoteMachines.add")
            } footer: {
                Text("Archipel uses ssh and puts a small helper in your home folder on each machine. Removing a machine removes the helper too.")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .motion(Motion.disclosure, value: store.machines.map(\.id))
        .formStyle(.grouped)
        .sheet(item: $sheet) { target in
            switch target {
            case .add:
                AddMachineSheet(store: store) { [model] machine in
                    // The active main window, which is behind this one.
                    model.activeWindow.addRemoteProject(on: machine)
                }
            case .edit(let machine): EditMachineSheet(store: store, machine: machine)
            case .addresses(let machine):
                MachineAddressesSheet(
                    machineName: machine.name, approvals: model.gitRelay.approvals.filter { $0.machine == machine.id }, remove: model.forgetAddress
                )
            case .remove(let machine):
                RemoveMachineSheet(
                    store: store, machine: machine, projectCount: model.projectCount(on: machine.id),
                    archivedProjectCount: model.archivedProjectCount(on: machine.id),
                    claudesHere: { [model] in model.claudesHere(on: machine.id) }
                )
            case .question(let machine): ConnectMachineSheet(name: machine.name, connection: store.connection(to: machine))
            }
        }
        // Not while another sheet is open: the one that removes a machine asks for itself.
        .onChange(of: sheet == nil ? askingMachine : nil, initial: true) { _, machine in
            if let machine { sheet = .question(machine) }
        }
    }

    private var askingMachine: Machine? {
        model.remoteMachines.machines.first {
            guard let connection = model.remoteMachines.connections[$0.id] else { return false }
            return connection.origin == .settings && connection.asked != nil
        }
    }
}

private struct MachinesEmptyState: View {
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: RemoteMachinesFeaturePreview.symbolName)
                .font(.title)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 4)
                .accessibilityHidden(true)
            Text("No machines yet")
                .font(.headline)
            Text("Add a Mac or Linux machine you can reach with ssh.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.remoteMachines.empty")
    }
}

private struct MachineRow: View {
    let machine: Machine
    let phase: RemoteMachine.Phase
    let reach: MachineReach
    let connect: () -> Void
    let disconnect: () -> Void
    let edit: () -> Void
    let showAddresses: () -> Void
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: RemoteMachinesFeaturePreview.symbolName)
                .font(.title3)
                .foregroundStyle(isConnected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(machine.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Group {
                    if machine.destination.text.caseInsensitiveCompare(machine.name) != .orderedSame {
                        Text(machine.destination.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    HStack(spacing: 5) {
                        if isBusy {
                            OrbitIndicator()
                                .controlSize(.mini)
                                .accessibilityHidden(true)
                                .motionTransition(.opacity, reduced: .fadeIn)
                        }
                        Text(status)
                            .contentTransition(.opacity)
                            .foregroundStyle(isFailed ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("settings.remoteMachines.machine.\(machine.name).status")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            connectButton
                .buttonStyle(.borderless)
            Menu {
                menuItems
            } label: {
                Label("More", systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More for \(machine.name)")
            .accessibilityIdentifier("settings.remoteMachines.machine.\(machine.name).more")
        }
        .motion(Motion.status, value: phase)
        .contextMenu {
            connectButton
            menuItems
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(machine.name)
        .accessibilityIdentifier("settings.remoteMachines.machine.\(machine.name)")
    }

    @ViewBuilder
    private var connectButton: some View {
        switch phase {
        case .idle, .failed: Button("Connect", action: connect)
        case .connecting, .installing, .waiting: Button("Stop", action: disconnect)
        case .connected: Button("Disconnect", action: disconnect)
        }
    }

    @ViewBuilder
    private var menuItems: some View {
        Button("Edit…", action: edit)
        Button("Approved Addresses…", action: showAddresses)
            .accessibilityIdentifier("settings.remoteMachines.machine.\(machine.name).addresses")
        Button("Remove…", role: .destructive, action: remove)
    }

    private var isConnected: Bool {
        if case .connected = phase { true } else { false }
    }

    private var isBusy: Bool { reach == .connecting }

    private var isFailed: Bool {
        if case .failed = phase { true } else { false }
    }

    private var status: String {
        if case .connected(let system) = phase { return String(localized: "Connected · \(system.summary)") }
        return switch reach {
        case .connected, .connecting:
            phase == .installing ? String(localized: "Copying Archipel's helper…") : String(localized: "Connecting…")
        case .retrying: String(localized: "Offline. Archipel keeps trying.")
        case .disconnected(let error): error?.localizedDescription ?? String(localized: "Not connected")
        }
    }
}

#if DEBUG
@MainActor
private func previewSettings(_ connections: [MachineConnection]) -> some View {
    let model = AppModel.preview()
    model.settings.remoteMachinesEnabled = true
    model.remoteMachines = RemoteMachineStore(preview: connections)
    return RemoteMachinesSettingsView()
        .environment(model)
        .frame(width: SheetLayout.wideWidth, height: 480)
}

@MainActor
private func previewMachines() -> [MachineConnection] {
    [
        MachineConnection(.preview("Studio", "alex@studio.local"), preview: .connected(.preview(os: "macos"))),
        MachineConnection(.preview("build-server", "build-server"), preview: .connected(.preview(arch: "x86_64"))),
        MachineConnection(.preview("Lab", "lab"), preview: .connecting),
        MachineConnection(.preview("Home", "alex@home.example.com"), preview: .waiting(until: .distantFuture, .timedOut)),
        MachineConnection(.preview("Old laptop", "alex@10.0.0.12"), preview: .failed(.hostKeyChanged(.preview))),
        MachineConnection(.preview("Spare", "spare"), preview: .idle),
    ]
}

#Preview("Empty") {
    previewSettings([])
}

#Preview("Empty, dark") {
    previewSettings([]).preferredColorScheme(.dark)
}

#Preview("Machines") {
    previewSettings(previewMachines())
}

#Preview("Machines, dark") {
    previewSettings(previewMachines()).preferredColorScheme(.dark)
}
#endif
