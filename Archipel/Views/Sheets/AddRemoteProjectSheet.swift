import RemoteFolderKit
import RemoteKit
import SwiftUI
import UISupport

/// Adds a project that is on another machine: which one, connecting to it, and the folder there.
struct AddRemoteProjectSheet: View {
    let store: RemoteMachineStore
    /// Gets the remote URL of the folder.
    let add: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var place: Place
    /// The picked row of the list of machines.
    @State private var selection: MachineChoice.ID?
    @State private var attempt: NewMachineAttempt
    @State private var browser: RemoteFolderBrowser?
    @State private var secret = ""
    /// The machine this sheet started to connect to, which ends if the sheet is left before it is there.
    @State private var startedID: Machine.ID?
    @FocusState private var isListFocused: Bool

    private static let lastMachineKey = "remoteProjects.lastMachine"
    private static let height: CGFloat = 450

    private enum Place: Equatable {
        case machines, newMachine
        case machine(Machine.ID)
    }

    private enum Step: Equatable {
        case machines, form, folders
        case connecting(MachineConnection.Asked.ID?)
        case failed
    }

    init(store: RemoteMachineStore, machineID: Machine.ID? = nil, add: @escaping (URL) -> Void) {
        self.store = store
        self.add = add
        _attempt = State(initialValue: NewMachineAttempt(store: store))
        let machines = store.machines
        if let machineID, machines.contains(where: { $0.id == machineID }) {
            _place = State(initialValue: .machine(machineID))
        } else {
            _place = State(initialValue: machines.isEmpty ? .newMachine : .machines)
        }
        let last = machineID ?? UserDefaults.standard.string(forKey: Self.lastMachineKey).flatMap(UUID.init(uuidString:))
        let preselected = machines.first { $0.id == last } ?? machines.first
        _selection = State(initialValue: preselected.map { .machine($0.id) } ?? .new)
    }

    // MARK: Where it is

    /// Nil as well when Settings removed the machine in the meantime.
    private var machine: Machine? {
        guard case .machine(let id) = place else { return nil }
        return store.machines.first { $0.id == id }
    }

    private var reach: MachineReach { machine.map { store.reach(of: $0.id) } ?? .disconnected(nil) }
    private var isConnected: Bool { reach == .connected }

    private var step: Step {
        if place == .newMachine {
            guard let connection = attempt.connection else { return .form }
            return .connecting(connection.asked?.id)
        }
        guard let machine else { return .machines }
        // Also when it asks again after the connection was lost while looking through the folders.
        if let asked = store.connections[machine.id]?.asked { return .connecting(asked.id) }
        if browser != nil || isConnected { return .folders }
        switch reach {
        case .connecting, .connected: return .connecting(nil)
        case .retrying, .disconnected: return .failed
        }
    }

    var body: some View {
        let step = step
        ZStack {
            switch step {
            case .machines:
                machineList.sheetTitle("Add Remote Project").transition(.crossfade)
            case .form:
                NewMachineForm(attempt: attempt).sheetTitle("Add Machine").transition(.crossfade)
            case .connecting:
                connectingStep.transition(.crossfade)
            case .failed:
                failedStep.transition(.crossfade)
            case .folders:
                if let browser, let machine {
                    RemoteFolderBrowserView(browser: browser, machineName: machine.name, reach: reach) { store.connect(machine, from: .sheet) }
                        .sheetTitle("Add Remote Project")
                        .transition(.crossfade)
                }
            }
        }
        .animation(reduceMotion ? nil : Motion.crossfade, value: step)
        .frame(width: SheetLayout.wideWidth, height: Self.height)
        .navigationTitle("Add Remote Project")
        .toolbar {
            if canGoBack(from: step) {
                ToolbarItem(placement: .automatic) {
                    Button("Back", action: goBack)
                        .untinted()
                        .accessibilityIdentifier("remoteProject.back")
                }
            }
            ToolbarItem(placement: .cancellationAction) {
                Button { dismiss() } label: {
                    // The buttons are all as wide as the widest. This is the width of Add Project, so
                    // they don't move from step to step.
                    Text("Cancel").frame(minWidth: 72)
                }
                .untinted()
                .accessibilityIdentifier("remoteProject.cancel")
            }
            ToolbarItem(placement: .confirmationAction) { confirmButton(for: step) }
        }
        .sheetButtons()
        .onAppear { if let machine { open(machine) } }
        .onChange(of: isConnected, initial: true) { if isConnected { showFolders() } }
        .onChange(of: attempt.added?.machine.id) { _, id in
            // Its connection is up, so the folders follow at once.
            if let id { place = .machine(id) }
        }
        .onDisappear {
            attempt.stop()
            abandonConnection()
        }
    }

    // MARK: Machines

    private var choices: [MachineChoice] { store.machines.map(MachineChoice.machine) + [.new] }

    private var machineList: some View {
        Form {
            Section {
                SheetSearchList(
                    items: choices,
                    selectedID: selection,
                    rowHeight: SheetLayout.tallSearchRowHeight,
                    onSelect: { choice in
                        selection = choice.id
                        isListFocused = true
                    },
                    onConfirm: open
                ) { choice, isSelected in
                    MachineChoiceRow(choice: choice, reach: reach(of: choice), isSelected: isSelected)
                } empty: {
                    EmptyView()
                }
                .focusable()
                .focused($isListFocused)
                .focusEffectDisabled()
                .onMoveCommand { direction in
                    switch direction {
                    case .up: moveSelection(by: -1)
                    case .down: moveSelection(by: 1)
                    default: break
                    }
                }
                .onAppear { isListFocused = true }
                .accessibilityIdentifier("remoteProject.machines")
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }

    private func reach(of choice: MachineChoice) -> MachineReach {
        if case .machine(let machine) = choice { store.reach(of: machine.id) } else { .disconnected(nil) }
    }

    private func moveSelection(by offset: Int) {
        let choices = choices
        let index = choices.firstIndex { $0.id == selection } ?? 0
        selection = choices[min(max(index + offset, 0), choices.count - 1)].id
    }

    // MARK: Connecting

    /// In the middle of the sheet, which is taller than the one these steps were made for.
    private var connectingStep: some View {
        Group {
            if place == .newMachine, let connection = attempt.connection {
                MachineConnectingSteps(connection: connection, name: attempt.name, secret: $attempt.secret)
            } else if let machine {
                MachineConnectingSteps(connection: store.connection(to: machine), name: machine.name, secret: $secret)
            }
        }
        .frame(height: SheetLayout.machineHeight)
    }

    private var failedStep: some View {
        MachineFailureStep(name: machine?.name ?? "", error: reach.error)
            .frame(height: SheetLayout.machineHeight)
            .accessibilityIdentifier("remoteProject.connectionFailure")
    }

    // MARK: Buttons

    @ViewBuilder
    private func confirmButton(for step: Step) -> some View {
        switch step {
        case .machines:
            Button("Continue") {
                if let choice = choices.first(where: { $0.id == selection }) { open(choice) }
            }
            .disabled(!choices.contains { $0.id == selection })
            .accessibilityIdentifier("remoteProject.continue")
        case .form:
            NewMachineButton(attempt: attempt)
        case .connecting:
            if place == .newMachine {
                NewMachineButton(attempt: attempt)
            } else if let machine {
                MachineAnswerButton(connection: store.connection(to: machine), secret: $secret)
            }
        case .failed:
            Button("Try Again") { if let machine { open(machine) } }
                .accessibilityIdentifier("remoteProject.tryAgain")
        case .folders:
            Button("Add Project") {
                browser?.confirm {
                    add($0)
                    dismiss()
                }
            }
            // Return goes into a folder here, so this takes Command-Return and has to be told to
            // look like the button that finishes the sheet.
            .keyboardShortcut(.return, modifiers: .command)
            .buttonStyle(.borderedProminent)
            .disabled(browser?.canConfirm != true || !isConnected)
            .help("Add this folder as a project (⌘↩)")
            .accessibilityIdentifier("remoteProject.add")
        }
    }

    private func canGoBack(from step: Step) -> Bool {
        switch step {
        case .machines: false
        case .form: !store.machines.isEmpty
        case .connecting, .failed, .folders: true
        }
    }

    // MARK: Moving on

    private func open(_ choice: MachineChoice) {
        switch choice {
        case .machine(let machine): open(machine)
        case .new: place = .newMachine
        }
    }

    private func open(_ machine: Machine) {
        place = .machine(machine.id)
        selection = .machine(machine.id)
        switch store.phase(of: machine.id) {
        case .connected:
            showFolders()
        case .idle, .failed:
            startedID = machine.id
            store.connect(machine, from: .sheet)
        case .connecting, .installing, .waiting:
            // Someone else wanted this connection, so it goes on without the sheet.
            store.connect(machine, from: .sheet)
        }
    }

    private func showFolders() {
        guard let machine else { return }
        startedID = nil
        UserDefaults.standard.set(machine.id.uuidString, forKey: Self.lastMachineKey)
        guard browser?.machine != machine.id else { return }
        browser = RemoteFolderBrowser(machine: machine.id) { [store] in
            if case .connected = store.phase(of: machine.id) { true } else { false }
        }
    }

    private func goBack() {
        if place == .newMachine, attempt.connection != nil {
            attempt.stop()
            return
        }
        abandonConnection()
        browser?.stop()
        browser = nil
        secret = ""
        // A machine that was just added is in the list now. The next one starts with an empty form.
        if attempt.added != nil { attempt = NewMachineAttempt(store: store) }
        place = .machines
    }

    private func abandonConnection() {
        if let startedID {
            store.disconnect(startedID)
        } else if let machine, let connection = store.connections[machine.id], connection.origin == .sheet, connection.asked != nil {
            // The question came over here, and nobody would see it any more.
            store.disconnect(machine.id)
        }
        startedID = nil
    }
}

private enum MachineChoice: Identifiable {
    enum ID: Hashable {
        case machine(Machine.ID), new
    }

    case machine(Machine)
    case new

    var id: ID {
        switch self {
        case .machine(let machine): .machine(machine.id)
        case .new: .new
        }
    }
}

private struct MachineChoiceRow: View {
    let choice: MachineChoice
    let reach: MachineReach
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            switch choice {
            case .machine(let machine):
                symbol(RemoteMachinesFeaturePreview.symbolName)
                VStack(alignment: .leading, spacing: 1) {
                    Text(machine.name)
                    if machine.destination.text.caseInsensitiveCompare(machine.name) != .orderedSame {
                        Text(machine.destination.text)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer(minLength: 8)
                if let state {
                    Text(state)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            case .new:
                symbol("plus")
                Text("New Machine")
                Spacer(minLength: 0)
            }
        }
        .searchRowSelection(isSelected)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .frame(width: 22)
            .accessibilityHidden(true)
    }

    private var identifier: String {
        switch choice {
        case .machine(let machine): "remoteProject.machine.\(machine.name)"
        case .new: "remoteProject.newMachine"
        }
    }

    private var state: String? {
        switch reach {
        case .disconnected(nil): String(localized: "Not connected")
        case .connecting: String(localized: "Connecting…")
        case .connected: String(localized: "Connected")
        case .retrying, .disconnected: String(localized: "Offline")
        }
    }
}

#if DEBUG
extension AddRemoteProjectSheet {
    fileprivate init(previewing connections: [MachineConnection], attempt: NewMachineAttempt? = nil, opening machineID: Machine.ID? = nil) {
        self.init(store: RemoteMachineStore(preview: connections), machineID: machineID) { _ in }
        if let attempt {
            _attempt = State(initialValue: attempt)
            _place = State(initialValue: .newMachine)
        }
    }

    /// Starts in `folder` of the pretended machine, with `query` typed.
    @MainActor
    fileprivate static func browsing(
        _ folder: String, query: String = "", enters: Bool = false, isDenied: Bool = false, isLost: RemoteError? = nil, name: String = "studio"
    ) -> Self {
        RemotePreview.registerRunner(deniesAll: isDenied)
        let connection = RemotePreview.connection(name: name, isLost.map { .failed($0) } ?? .connected(.preview()))
        var sheet = Self(previewing: [connection], opening: RemotePreview.studioID)
        let browser = RemoteFolderBrowser(machine: RemotePreview.studioID) { true }
        browser.open(folder)
        if !query.isEmpty {
            Task {
                try? await Task.sleep(for: .milliseconds(200))
                browser.query = query
                if enters { browser.enter() }
            }
        }
        sheet._browser = State(initialValue: browser)
        return sheet
    }

    @MainActor fileprivate static var machines: Self {
        Self(previewing: [
            RemotePreview.connection(.connected(.preview())),
            MachineConnection(.preview("Entwicklungsrechner im Rechenzentrum Frankfurt am Main", "alexandra.beispiel@entwicklung-01.frankfurt.example.com"), preview: .idle),
            MachineConnection(.preview("home", "alex@home.example.com"), preview: .waiting(until: .distantFuture, .timedOut)),
        ])
    }
}

#Preview("Machines") { AddRemoteProjectSheet.machines }

#Preview("Machines, dark") { AddRemoteProjectSheet.machines.preferredColorScheme(.dark) }

#Preview("No machines yet") { AddRemoteProjectSheet(previewing: []) }

#Preview("Refused, dark") {
    AddRemoteProjectSheet(previewing: [], attempt: NewMachineAttempt(
        previewing: "alex@studio.local", failure: .unreachable("ssh: connect to host studio.local port 22: Connection refused")
    ))
    .preferredColorScheme(.dark)
}

#Preview("Password") {
    AddRemoteProjectSheet(previewing: [], attempt: NewMachineAttempt(
        previewing: "alex@studio.local",
        connection: MachineConnection(.preview("studio.local", "alex@studio.local"), preview: .connecting, asking: .secret(prompt: "alex@studio.local's password:"))
    ))
}

#Preview("Connecting") {
    AddRemoteProjectSheet(previewing: [RemotePreview.connection(.connecting)], opening: RemotePreview.studioID)
}

#Preview("Can't connect") {
    AddRemoteProjectSheet(previewing: [RemotePreview.connection(.failed(.hostKeyChanged(.preview)))], opening: RemotePreview.studioID)
}

#Preview("Folders") { AddRemoteProjectSheet.browsing("/home/alex/code") }

#Preview("Folders, dark") { AddRemoteProjectSheet.browsing("/home/alex/code").preferredColorScheme(.dark) }

#Preview("Folders, filtered") { AddRemoteProjectSheet.browsing("/home/alex/code", query: "or") }

#Preview("Folders, unknown path") { AddRemoteProjectSheet.browsing("/home/alex/code", query: "~/x", enters: true) }

#Preview("Folders, long names and cut") {
    AddRemoteProjectSheet.browsing("/home/alex/Kundenprojekte/Donaudampfschifffahrtsgesellschaft", name: "Entwicklungsrechner")
}

#Preview("Folders, empty") { AddRemoteProjectSheet.browsing("/home/alex/empty") }

#Preview("Folders, error") { AddRemoteProjectSheet.browsing("", isDenied: true) }

#Preview("Folders, connection lost") {
    AddRemoteProjectSheet.browsing("/home/alex/code", isLost: .needsAnswer)
}
#endif
