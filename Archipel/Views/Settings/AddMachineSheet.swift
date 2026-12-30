import AgentKit
import RemoteKit
import SwiftUI
import UISupport

/// Connects to a machine that isn't in the list yet. It only joins the list when that worked, so
/// whoever cancels on the way leaves nothing in Archipel.
@Observable
final class NewMachineAttempt {
    let store: RemoteMachineStore
    var host = "" {
        didSet { if host != oldValue { failure = nil } }
    }
    /// Nil while the name follows the host.
    private var typedName: String?
    var claudeRunsOn = Machine.ClaudeLocation.machine
    var secret = ""
    private(set) var connection: MachineConnection?
    private(set) var failure: String?
    private(set) var added: Added?
    @ObservationIgnored private var task: Task<Void, Never>?

    struct Added {
        let machine: Machine
        let system: RemoteSystem
    }

    init(store: RemoteMachineStore) {
        self.store = store
    }

    var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// What the machine will be called.
    var name: String {
        let typed = typedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return typed.isEmpty ? MachineFields.name(for: trimmedHost) : typed
    }

    /// The text of the name field. The system also writes it back unchanged, which is no edit.
    var nameText: String {
        get { typedName ?? MachineFields.name(for: trimmedHost) }
        set { if newValue != nameText { typedName = newValue } }
    }

    func connect() {
        guard connection == nil else { return }
        let destination: SSHDestination
        switch MachineFields.destination(trimmedHost, in: store) {
        case .success(let value): destination = value
        case .failure(let problem):
            failure = problem.message
            return
        }
        failure = nil
        let machine = Machine(id: store.idForNewMachine(at: destination), name: name, destination: destination, claudeRunsOn: claudeRunsOn)
        let connection = MachineConnection(machine)
        self.connection = connection
        task = Task {
            do {
                let system = try await store.connectAndWait(connection)
                guard !Task.isCancelled else { return }
                store.add(machine, connection: connection)
                added = Added(machine: machine, system: system)
            } catch {
                // Otherwise it keeps trying in the background, although the machine was never added.
                connection.disconnect()
                guard !Task.isCancelled else { return }
                self.connection = nil
                if !(error is CancellationError) { failure = error.localizedDescription }
            }
        }
    }

    /// Back to the form, with what was typed. Does nothing once the machine is in the list.
    func stop() {
        guard added == nil else { return }
        task?.cancel()
        connection?.disconnect()
        connection = nil
    }

    #if DEBUG
    init(previewing host: String, failure: RemoteError? = nil, connection: MachineConnection? = nil, system: RemoteSystem? = nil) {
        store = RemoteMachineStore(preview: [])
        self.host = host
        self.failure = failure?.localizedDescription
        self.connection = connection
        added = system.map { Added(machine: .preview(MachineFields.name(for: host), host), system: $0) }
    }
    #endif
}

/// Asks for the host and name of a new machine.
struct NewMachineForm: View {
    @Bindable var attempt: NewMachineAttempt
    @State private var suggestions: [String] = []
    @FocusState private var isHostFocused: Bool

    var body: some View {
        Form {
            Section {
                TextField("Host", text: $attempt.host, prompt: Text("user@host"))
                    .focused($isHostFocused)
                    .textInputSuggestions {
                        ForEach(matches, id: \.self) { Text(verbatim: $0).textInputCompletion($0) }
                    }
                    .accessibilityIdentifier("settings.remoteMachines.sheet.host")
                TextField("Name", text: $attempt.nameText)
                    .accessibilityIdentifier("settings.remoteMachines.sheet.name")
                ClaudeLocationPicker(selection: $attempt.claudeRunsOn)
            } footer: {
                if let failure = attempt.failure {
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
        .task { suggestions = await RemoteMachineStore.configuredHosts() }
    }

    private var matches: [String] {
        let host = attempt.trimmedHost
        guard !host.isEmpty else { return suggestions }
        return suggestions.filter { $0.localizedCaseInsensitiveContains(host) && $0 != host }
    }
}

/// The button that goes with `NewMachineForm` and the steps after it.
struct NewMachineButton: View {
    @Bindable var attempt: NewMachineAttempt

    var body: some View {
        if let connection = attempt.connection {
            MachineAnswerButton(connection: connection, secret: $attempt.secret)
        } else {
            Button(attempt.failure == nil ? "Connect" : "Try Again") { attempt.connect() }
                .disabled(attempt.trimmedHost.isEmpty)
                .accessibilityIdentifier("settings.remoteMachines.sheet.connect")
        }
    }
}

/// Adds a machine from Settings.
struct AddMachineSheet: View {
    /// Goes on to pick a folder on the new machine. Nil offers no such thing.
    var addProject: ((Machine.ID) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var attempt: NewMachineAttempt

    init(store: RemoteMachineStore, addProject: ((Machine.ID) -> Void)? = nil) {
        self.addProject = addProject
        _attempt = State(initialValue: NewMachineAttempt(store: store))
    }

    private enum Step: Equatable {
        case form, connecting, asking(MachineConnection.Asked.ID), added
    }

    private var step: Step {
        if attempt.added != nil { return .added }
        guard let connection = attempt.connection else { return .form }
        return connection.asked.map { .asking($0.id) } ?? .connecting
    }

    var body: some View {
        ZStack {
            switch step {
            case .form:
                NewMachineForm(attempt: attempt).sheetTitle("Add Machine").transition(.crossfade)
            case .connecting, .asking:
                if let connection = attempt.connection {
                    MachineConnectingSteps(connection: connection, name: attempt.name, secret: $attempt.secret)
                        .transition(.crossfade)
                }
            case .added:
                if let added = attempt.added { addedStep(added).transition(.crossfade) }
            }
        }
        .animation(reduceMotion ? nil : Motion.crossfade, value: step)
        .frame(width: SheetLayout.width, height: SheetLayout.machineHeight)
        .navigationTitle("Add Machine")
        .toolbar {
            if attempt.added == nil {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .untinted()
                        .accessibilityIdentifier("settings.remoteMachines.sheet.cancel")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                if attempt.added != nil {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("settings.remoteMachines.sheet.done")
                } else {
                    NewMachineButton(attempt: attempt)
                }
            }
        }
        .sheetButtons()
        .onDisappear { attempt.stop() }
    }

    private func addedStep(_ added: NewMachineAttempt.Added) -> some View {
        MachineStep(
            symbolName: "checkmark.circle.fill", symbolStyle: AnyShapeStyle(.green),
            title: String(localized: "\(added.machine.name) is connected"), message: added.system.summary
        ) {
            if let addProject {
                Button("Add Remote Project…") {
                    dismiss()
                    addProject(added.machine.id)
                }
                .buttonStyle(.link)
                .accessibilityIdentifier("settings.remoteMachines.sheet.addProject")
            }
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

/// Where Claude's own process runs, with what that means for the login.
struct ClaudeLocationPicker: View {
    @Binding var selection: Machine.ClaudeLocation
    @Environment(AppModel.self) private var model: AppModel?

    var body: some View {
        Picker(selection: $selection) {
            Text("The Machine").tag(Machine.ClaudeLocation.machine)
            Text("This Mac").tag(Machine.ClaudeLocation.thisMac)
        } label: {
            Text("Claude runs on")
            Text(explanation)
        }
        .accessibilityIdentifier("settings.remoteMachines.claudeLocation")
    }

    private var explanation: String {
        switch selection {
        case .machine: String(localized: "Keeps working while your Mac sleeps. Your Claude login is stored on the machine.")
        case .thisMac: [String(localized: "Your Claude login stays on this Mac. Claude pauses when your Mac sleeps, and works in terminals only, not in chats or runs."), ignored].compactMap(\.self).joined(separator: " ")
        }
    }

    private var ignored: String? {
        guard let options = model?.claudeOptionsIgnoredHere, !options.isEmpty else { return nil }
        return String(localized: "These arguments from your presets aren't used there: \(options.formatted(.list(type: .and)))")
    }
}

/// Changes a machine's name, host or where Claude runs.
struct EditMachineSheet: View {
    let store: RemoteMachineStore
    let machine: Machine
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var host: String
    @State private var claudeRunsOn: Machine.ClaudeLocation
    @State private var failure: String?

    init(store: RemoteMachineStore, machine: Machine) {
        self.store = store
        self.machine = machine
        _name = State(initialValue: machine.name)
        _host = State(initialValue: machine.destination.text)
        _claudeRunsOn = State(initialValue: machine.claudeRunsOn)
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
                ClaudeLocationPicker(selection: $claudeRunsOn)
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
        .sheetTitle("Edit Machine")
        .frame(width: SheetLayout.width)
        .fixedSize(horizontal: false, vertical: true)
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
            store.setClaudeLocation(claudeRunsOn, for: machine.id)
            // Last, since it starts sessions again that were waiting for the machine.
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
        addProject = { _ in }
        _attempt = State(initialValue: NewMachineAttempt(previewing: host, failure: failure, connection: connection, system: system))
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

#Preview("Edit, arguments that aren't used") {
    let model = AppModel.emptyPreview()
    model.settings.launchPresets = [LaunchPreset(agentID: "claude", name: "Mine", arguments: "--dangerously-skip-permissions --append-system-prompt 'Be brief.'")]
    var machine = Machine.preview("Studio", "alex@studio.local")
    machine.claudeRunsOn = .thisMac
    return EditMachineSheet(store: RemoteMachineStore(preview: []), machine: machine)
        .environment(model)
}

#Preview("Edit, dark") {
    EditMachineSheet(store: RemoteMachineStore(preview: []), machine: .preview("Studio", "alex@studio.local"))
        .preferredColorScheme(.dark)
}
#endif
