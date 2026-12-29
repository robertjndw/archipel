import RemoteKit
import SwiftUI
import UISupport

/// Removes a machine together with the helper on it. That needs a connection, so without one the
/// sheet connects first, and offers to clean up the list alone when that fails.
struct RemoveMachineSheet: View {
    let store: RemoteMachineStore
    let machine: Machine
    /// How many projects in the sidebar are on it.
    var projectCount = 0
    /// How many are in archived islands.
    var archivedProjectCount = 0
    /// The names of the sessions whose Claude runs on this Mac. The helper does not know of them.
    var claudesHere: () -> [String] = { [] }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var step = Step.confirming
    /// Nil until the machine was asked.
    @State private var sessions: MachineConnection.RunningSessions?
    @State private var secret = ""
    @State private var work: Task<Void, Never>?
    /// Whether the connection is only there to remove the helper, and ends if that is called off.
    @State private var hasConnected = false

    fileprivate enum Step: Equatable {
        case confirming, connecting, removing
        case failed(String)
    }

    private var connection: MachineConnection? { store.connections[machine.id] }

    var body: some View {
        ZStack {
            switch step {
            case .confirming:
                MachineStep(title: String(localized: "Remove “\(machine.name)”?"), message: consequences) {}
                    .transition(.crossfade)
            case .connecting:
                if let connection {
                    MachineConnectingSteps(connection: connection, name: machine.name, secret: $secret)
                        .transition(.crossfade)
                }
            case .removing:
                MachineStep(title: String(localized: "Removing \(machine.name)…")) { OrbitIndicator() }
                    .transition(.crossfade)
            case .failed(let reason):
                MachineStep(title: String(localized: "The helper is still on the machine"), message: reason) {
                    Text(([String(localized: "You can remove \(machine.name) from the list anyway. The helper and any sessions stay where they are.")] + projectsLeft)
                        .joined(separator: " "))
                        .font(.callout)
                    if let claudesEnding {
                        Text(claudesEnding)
                            .font(.callout)
                    }
                    Button("Try Again", action: remove)
                        .buttonStyle(.link)
                        .foregroundStyle(.tint)
                        .accessibilityIdentifier("settings.remoteMachines.remove.retry")
                }
                .transition(.crossfade)
            }
        }
        .animation(reduceMotion ? nil : Motion.crossfade, value: step)
        .animation(reduceMotion ? nil : Motion.crossfade, value: connection?.asked)
        .frame(width: SheetLayout.width, height: SheetLayout.machineHeight)
        .navigationTitle("Remove Machine")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", action: cancel)
                    .untinted()
                    // By now sessions may have ended and the helper may be gone.
                    .disabled(step == .removing)
                    .accessibilityIdentifier("settings.remoteMachines.remove.cancel")
            }
            ToolbarItem(placement: .confirmationAction) { confirmButton }
        }
        .sheetButtons()
        .interactiveDismissDisabled(step == .removing)
        .task { await countSessions() }
    }

    // Return never removes anything. SwiftUI gives it to whatever button confirms, a destructive one
    // included, unless told otherwise.
    @ViewBuilder
    private var confirmButton: some View {
        switch step {
        case .confirming, .removing:
            Button("Remove", role: .destructive, action: remove)
                .keyboardShortcut(nil)
                .disabled(step == .removing)
                .accessibilityIdentifier("settings.remoteMachines.remove.confirm")
        case .connecting:
            if let connection { MachineAnswerButton(connection: connection, secret: $secret) }
        case .failed:
            Button("Remove from List", role: .destructive) {
                store.remove(machine.id)
                dismiss()
            }
            .keyboardShortcut(nil)
            .accessibilityIdentifier("settings.remoteMachines.remove.listOnly")
        }
    }

    private var consequences: String {
        var sentences = [String(localized: "Archipel also removes its helper from the machine.")]
        let ours = sessions?.ours ?? 0
        if ours > 0 {
            sentences.append(ours == 1
                ? String(localized: "This ends the session running there.")
                : String(localized: "This ends the \(ours) sessions running there."))
        }
        if let claudesEnding { sentences.append(claudesEnding) }
        let others = sessions?.others ?? 0
        if others > 0 {
            sentences.append(others == 1
                ? String(localized: "One session belongs to another Mac. It keeps running, but can't be opened until that Mac connects again.")
                : String(localized: "\(others) sessions belong to other Macs. They keep running, but can't be opened until those Macs connect again."))
        }
        return (sentences + projectsLeft).joined(separator: " ")
    }

    /// Nothing if there are none.
    private var projectsLeft: [String] {
        inSidebar + inArchive
    }

    private var inArchive: [String] {
        switch archivedProjectCount {
        case 0: []
        case 1: [String(localized: "Its project in an archived island can't be opened until you add \(machine.destination.text) again.")]
        default: [String(localized: "Its \(archivedProjectCount) projects in archived islands can't be opened until you add \(machine.destination.text) again.")]
        }
    }

    private var inSidebar: [String] {
        switch projectCount {
        case 0: []
        case 1: [String(localized: "Its project stays in the sidebar, but can't be opened until you add \(machine.destination.text) again.")]
        default: [String(localized: "Its \(projectCount) projects stay in the sidebar, but can't be opened until you add \(machine.destination.text) again.")]
        }
    }

    private var claudesEnding: String? {
        let names = claudesHere()
        guard let first = names.first else { return nil }
        if names.count == 1 { return String(localized: "This ends \"\(first)\", whose Claude runs on this Mac.") }
        var shown = names.prefix(3).map { "\"\($0)\"" }
        if names.count > 3 { shown.append(String(localized: "\(names.count - 3) more")) }
        return String(localized: "This ends \(names.count) sessions whose Claude runs on this Mac: \(shown.formatted(.list(type: .and))).")
    }

    // MARK: Removing

    private func countSessions() async {
        guard let connection, case .connected = connection.phase else { return }
        sessions = try? await connection.runningSessions()
    }

    private func remove() {
        let connection = store.connection(to: machine)
        let claudes = claudesHere()
        if case .connected = connection.phase {
            step = .removing
        } else {
            step = .connecting
            hasConnected = true
        }
        work = Task {
            do {
                if step == .connecting {
                    _ = try await store.connectAndWait(connection)
                    step = .removing
                }
                // Asked again even if it was known: only what the user has read may happen.
                let current = try await connection.runningSessions()
                guard current == sessions ?? .init(), claudesHere() == claudes else {
                    sessions = current
                    step = .confirming
                    return
                }
                try await connection.uninstall(force: current.others > 0)
                store.remove(machine.id)
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                // Whoever is removing it does not want it to keep trying.
                if step == .connecting { store.disconnect(machine.id) }
                step = .failed(error.localizedDescription)
            }
        }
    }

    private func cancel() {
        work?.cancel()
        if hasConnected { store.disconnect(machine.id) }
        dismiss()
    }
}

#if DEBUG
extension RemoveMachineSheet {
    fileprivate init(
        previewing step: Step, sessions: MachineConnection.RunningSessions? = nil, projectCount: Int = 0, archivedProjectCount: Int = 0, claudes: [String] = []
    ) {
        let connection = MachineConnection(.preview("Studio", "alex@studio.local"), preview: .connecting)
        self.init(
            store: RemoteMachineStore(preview: [connection]), machine: connection.machine, projectCount: projectCount,
            archivedProjectCount: archivedProjectCount, claudesHere: { claudes }
        )
        _step = State(initialValue: step)
        _sessions = State(initialValue: sessions)
    }
}

#Preview("Remove") {
    RemoveMachineSheet(previewing: .confirming)
}

#Preview("Remove, sessions, dark") {
    RemoveMachineSheet(previewing: .confirming, sessions: .init(ours: 2, others: 1), projectCount: 3)
        .preferredColorScheme(.dark)
}

#Preview("Remove, Claude on this Mac") {
    RemoveMachineSheet(previewing: .confirming, sessions: .init(ours: 2), claudes: ["Fix the login", "Look into slow tests"])
}

#Preview("Remove, archived projects") {
    RemoveMachineSheet(previewing: .confirming, projectCount: 1, archivedProjectCount: 2)
}

#Preview("Removing") {
    RemoveMachineSheet(previewing: .removing)
}

#Preview("Not reached") {
    RemoveMachineSheet(previewing: .failed("The machine can't be reached. ssh: connect to host studio.local port 22: Operation timed out"), projectCount: 3)
}

#Preview("Not reached, dark") {
    RemoveMachineSheet(previewing: .failed("The machine can't be reached. ssh: connect to host studio.local port 22: Operation timed out"))
        .preferredColorScheme(.dark)
}
#endif
