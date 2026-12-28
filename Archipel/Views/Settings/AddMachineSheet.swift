import RemoteKit
import SwiftUI
import UISupport

/// Adds a machine by connecting to it once. It only joins the list when that worked, so whoever
/// cancels on the way leaves nothing in Archipel.
struct AddMachineSheet: View {
    let store: RemoteMachineStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var host = ""
    /// Nil while the name follows the host.
    @State private var typedName: String?
    @State private var suggestions: [String] = []
    @State private var connection: MachineConnection?
    @State private var attempt: Task<Void, Never>?
    @State private var secret = ""
    @State private var failure: String?
    @State private var added: Added?
    @FocusState private var isHostFocused: Bool

    private struct Added: Equatable {
        let name: String
        let system: RemoteSystem
    }

    private enum Step: Equatable {
        case form, connecting, asking(MachineConnection.Asked.ID), added
    }

    private var step: Step {
        if added != nil { return .added }
        guard let connection else { return .form }
        return connection.asked.map { .asking($0.id) } ?? .connecting
    }

    private var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var name: String {
        let typed = typedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return typed.isEmpty ? MachineFields.name(for: trimmedHost) : typed
    }

    var body: some View {
        ZStack {
            switch step {
            case .form:
                form.transition(.opacity)
            case .connecting, .asking:
                if let connection {
                    MachineConnectingSteps(connection: connection, name: name, secret: $secret)
                        .transition(.opacity)
                }
            case .added:
                if let added { addedStep(added).transition(.opacity) }
            }
        }
        .animation(reduceMotion ? nil : Motion.crossfade, value: step)
        .frame(width: SheetLayout.width, height: SheetLayout.machineHeight)
        .navigationTitle("Add Machine")
        .toolbar {
            if added == nil {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .untinted()
                        .accessibilityIdentifier("settings.remoteMachines.sheet.cancel")
                }
            }
            ToolbarItem(placement: .confirmationAction) { confirmButton }
        }
        .sheetButtons()
        .task { suggestions = await RemoteMachineStore.configuredHosts() }
        .onDisappear(perform: stop)
    }

    // MARK: Steps

    private var form: some View {
        Form {
            Section {
                TextField("Host", text: $host, prompt: Text("user@host"))
                    .focused($isHostFocused)
                    .textInputSuggestions {
                        ForEach(matches, id: \.self) { Text(verbatim: $0).textInputCompletion($0) }
                    }
                    .accessibilityIdentifier("settings.remoteMachines.sheet.host")
                    .onChange(of: host) { failure = nil }
                TextField("Name", text: nameField)
                    .accessibilityIdentifier("settings.remoteMachines.sheet.name")
            } footer: {
                if let failure {
                    SheetFailureLabel(failure)
                        .accessibilityIdentifier("settings.remoteMachines.sheet.failure")
                } else {
                    Text("Enter user@host or a name from your ssh config. Archipel connects with your ssh keys and settings.")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { isHostFocused = true }
    }

    private func addedStep(_ added: Added) -> some View {
        MachineStep(
            symbolName: "checkmark.circle.fill", symbolStyle: AnyShapeStyle(.green),
            title: String(localized: "\(added.name) is connected"), message: added.system.summary
        ) {
            Text("You can't open projects on it yet. That comes in a later version.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("settings.remoteMachines.sheet.added")
        // Escape should close the sheet here too, and there is no Cancel button left to take it.
        .background {
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var confirmButton: some View {
        if added != nil {
            Button("Done") { dismiss() }
                .accessibilityIdentifier("settings.remoteMachines.sheet.done")
        } else if let connection {
            MachineAnswerButton(connection: connection, secret: $secret)
        } else {
            Button(failure == nil ? "Connect" : "Try Again", action: connect)
                .disabled(trimmedHost.isEmpty)
                .accessibilityIdentifier("settings.remoteMachines.sheet.connect")
        }
    }

    // MARK: Fields

    /// The system also writes the text back unchanged, which is no edit.
    private var nameField: Binding<String> {
        Binding { typedName ?? MachineFields.name(for: trimmedHost) } set: { new in
            if new != typedName ?? MachineFields.name(for: trimmedHost) { typedName = new }
        }
    }

    private var matches: [String] {
        guard !trimmedHost.isEmpty else { return suggestions }
        return suggestions.filter { $0.localizedCaseInsensitiveContains(trimmedHost) && $0 != trimmedHost }
    }

    // MARK: Connecting

    private func connect() {
        guard connection == nil else { return }
        let destination: SSHDestination
        switch MachineFields.destination(trimmedHost, in: store) {
        case .success(let value): destination = value
        case .failure(let problem):
            failure = problem.message
            return
        }
        failure = nil
        let machine = Machine(name: name, destination: destination)
        let connection = MachineConnection(machine)
        self.connection = connection
        attempt = Task {
            do {
                let system = try await connection.connectAndWait()
                guard !Task.isCancelled else { return }
                store.add(machine, connection: connection)
                added = Added(name: machine.name, system: system)
            } catch {
                // Otherwise it keeps trying in the background, although the machine was never added.
                connection.disconnect()
                guard !Task.isCancelled else { return }
                self.connection = nil
                if !(error is CancellationError) { failure = error.localizedDescription }
            }
        }
    }

    private func stop() {
        attempt?.cancel()
        if added == nil { connection?.disconnect() }
    }
}

/// What the sheets for adding and editing a machine have in common.
enum MachineFields {
    struct Problem: Error {
        let message: String
    }

    static func destination(_ text: String, in store: RemoteMachineStore, besides id: Machine.ID? = nil) -> Result<SSHDestination, Problem> {
        guard let destination = SSHDestination(text) else {
            return .failure(Problem(message: String(localized: "This isn't a host ssh can use. Enter something like alex@example.com.")))
        }
        if let existing = store.machine(at: destination, besides: id) {
            return .failure(Problem(message: String(localized: "This host is already in the list as \(existing.name).")))
        }
        return .success(destination)
    }

    /// The host without user and port. Those say how to get there and not which machine it is.
    static func name(for host: String) -> String {
        guard host.lowercased().hasPrefix("ssh://") else {
            return host.lastIndex(of: "@").map { String(host[host.index(after: $0)...]) } ?? host
        }
        return URLComponents(string: host)?.host ?? String(host.dropFirst("ssh://".count))
    }
}

/// Changes a machine's name or host.
struct EditMachineSheet: View {
    let store: RemoteMachineStore
    let machine: Machine
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var host: String
    @State private var failure: String?

    init(store: RemoteMachineStore, machine: Machine) {
        self.store = store
        self.machine = machine
        _name = State(initialValue: machine.name)
        _host = State(initialValue: machine.destination.text)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name)
                    .accessibilityIdentifier("settings.remoteMachines.edit.name")
                TextField("Host", text: $host, prompt: Text("user@host"))
                    .accessibilityIdentifier("settings.remoteMachines.edit.host")
                    .onChange(of: host) { failure = nil }
            } footer: {
                if let failure {
                    SheetFailureLabel(failure)
                } else {
                    Text("If you change the host, Archipel disconnects. Its helper stays on the old host.")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: SheetLayout.width)
        .fixedSize(horizontal: false, vertical: true)
        .navigationTitle("Edit Machine")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .untinted()
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save)
                    .disabled(trimmedName.isEmpty || trimmedHost.isEmpty)
                    .accessibilityIdentifier("settings.remoteMachines.edit.save")
            }
        }
        .sheetButtons()
    }

    private func save() {
        switch MachineFields.destination(trimmedHost, in: store, besides: machine.id) {
        case .success(let destination):
            store.rename(machine.id, to: trimmedName)
            store.setDestination(destination, for: machine.id)
            dismiss()
        case .failure(let problem):
            failure = problem.message
        }
    }
}

#if DEBUG
extension AddMachineSheet {
    fileprivate init(previewing host: String, failure: RemoteError? = nil, connection: MachineConnection? = nil, system: RemoteSystem? = nil) {
        self.init(store: RemoteMachineStore(preview: []))
        _host = State(initialValue: host)
        _failure = State(initialValue: failure?.localizedDescription)
        _connection = State(initialValue: connection)
        _added = State(initialValue: system.map { Added(name: MachineFields.name(for: host), system: $0) })
    }
}

#Preview("Empty") {
    AddMachineSheet(previewing: "")
}

#Preview("Failed") {
    AddMachineSheet(previewing: "alex@studio.local", failure: .unreachable("ssh: connect to host studio.local port 22: Connection refused"))
}

#Preview("Failed, longest, dark") {
    AddMachineSheet(previewing: "alex@studio.local", failure: .hostKeyChanged(.preview))
        .preferredColorScheme(.dark)
}

#Preview("Connecting, dark") {
    AddMachineSheet(previewing: "studio", connection: MachineConnection(.preview("studio", "studio"), preview: .connecting))
        .preferredColorScheme(.dark)
}

#Preview("Password") {
    AddMachineSheet(previewing: "alex@studio.local", connection: MachineConnection(
        .preview("studio.local", "alex@studio.local"), preview: .connecting, asking: .secret(prompt: "alex@studio.local's password:")
    ))
}

#Preview("Security key") {
    AddMachineSheet(previewing: "alex@studio.local", connection: MachineConnection(
        .preview("studio.local", "alex@studio.local"), preview: .connecting, asking: .previewSecurityKey
    ))
}

#Preview("Added") {
    AddMachineSheet(previewing: "alex@studio.local", system: .preview())
}

#Preview("Added, dark") {
    AddMachineSheet(previewing: "alex@studio.local", system: .preview())
        .preferredColorScheme(.dark)
}

#Preview("Edit") {
    EditMachineSheet(store: RemoteMachineStore(preview: []), machine: .preview("Studio", "alex@studio.local"))
}

#Preview("Edit, dark") {
    EditMachineSheet(store: RemoteMachineStore(preview: []), machine: .preview("Studio", "alex@studio.local"))
        .preferredColorScheme(.dark)
}
#endif
