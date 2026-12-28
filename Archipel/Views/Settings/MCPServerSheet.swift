import ArchipelCore
import SwiftUI

/// Adds an MCP server or edits one. Secret values live only here and in the store's Keychain
/// write, never in the `MCPServerConfig`.
struct MCPServerSheet: View {
    let store: MCPServerStore
    let isNew: Bool
    @Environment(\.dismiss) private var dismiss

    @State private var draft: MCPServerConfig
    // One list per kind, so switching the type never turns environment variables into headers.
    @State private var environment: [MCPServerConfig.Variable]
    @State private var headers: [MCPServerConfig.Variable]
    @State private var values: [MCPServerConfig.Variable.ID: String]
    @State private var edited: [MCPServerConfig.Problem.Field] = []
    @State private var hasTriedToSave = false
    @State private var saveError: String?
    @State private var confirmsRemove = false
    @State private var confirmsDiscard = false
    /// State like the draft, because init runs again with every change behind the sheet, and gives a
    /// new server another id each time.
    @State private var initial: Contents

    init(store: MCPServerStore, server: MCPServerConfig? = nil) {
        self.store = store
        isNew = server == nil
        let initial = server ?? MCPServerConfig()
        _draft = State(initialValue: initial)
        _environment = State(initialValue: initial.transport == .stdio ? initial.variables : [])
        _headers = State(initialValue: initial.transport == .stdio ? [] : initial.variables)
        var loaded: [MCPServerConfig.Variable.ID: String] = [:]
        for variable in initial.variables where server != nil {
            loaded[variable.id] = store.value(for: variable, of: initial)
        }
        _values = State(initialValue: loaded)
        _initial = State(initialValue: Contents(
            draft: initial, environment: _environment.wrappedValue, headers: _headers.wrappedValue, values: loaded
        ))
    }

    /// Everything that can be typed here, the lists of both types included.
    private struct Contents: Equatable {
        var draft: MCPServerConfig
        var variables: [[String]]

        init(draft: MCPServerConfig, environment: [MCPServerConfig.Variable], headers: [MCPServerConfig.Variable], values: [MCPServerConfig.Variable.ID: String]) {
            self.draft = draft
            // The two lists have it.
            self.draft.variables = []
            // A row that was added and left empty is nothing to lose.
            variables = [environment, headers].map { list in
                list.map { [$0.name, values[$0.id] ?? ""] }.filter { $0 != ["", ""] }.flatMap(\.self)
            }
        }
    }

    private var hasChanges: Bool {
        Contents(draft: draft, environment: environment, headers: headers, values: values) != initial
    }

    private var isCommand: Bool { draft.transport == .stdio }

    /// What would be saved: only the variables of the active type.
    private var config: MCPServerConfig {
        var config = draft
        config.variables = isCommand ? environment : headers
        return config
    }

    private var problems: [MCPServerConfig.Problem] {
        config.problems(among: store.servers)
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $draft.name)
                    .accessibilityIdentifier("settings.mcp.sheet.name")
                    .onChange(of: draft.name) { markEdited(.name) }
                note(for: .name)

                Picker("Type", selection: $draft.transport) {
                    Text("Command").tag(MCPServerConfig.Transport.stdio)
                    Text("HTTP").tag(MCPServerConfig.Transport.http)
                    Text("SSE").tag(MCPServerConfig.Transport.sse)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.mcp.sheet.type")

                if isCommand {
                    TextField("Command", text: $draft.command, prompt: Text("npx"))
                        .font(.body.monospaced())
                        .accessibilityIdentifier("settings.mcp.sheet.command")
                        .onChange(of: draft.command) { markEdited(.command) }
                    note(for: .command)
                    TextField("Arguments", text: $draft.arguments)
                        .font(.body.monospaced())
                        .accessibilityIdentifier("settings.mcp.sheet.arguments")
                        .onChange(of: draft.arguments) { markEdited(.arguments) }
                    note(for: .arguments)
                } else {
                    TextField("Address", text: $draft.url, prompt: Text("https://"))
                        .accessibilityIdentifier("settings.mcp.sheet.url")
                        .onChange(of: draft.url) { markEdited(.url) }
                    note(for: .url)
                }
            }

            Section {
                let list = isCommand ? $environment : $headers
                ForEach(Array(list.wrappedValue.enumerated()), id: \.element.id) { index, variable in
                    variableRow(list: list, index: index, variable: variable)
                }
                Button(isCommand ? "Add Variable" : "Add Header", systemImage: "plus") {
                    list.wrappedValue.append(MCPServerConfig.Variable())
                }
                .accessibilityIdentifier("settings.mcp.sheet.addVariable")
            } header: {
                Text(isCommand ? "Environment" : "Headers")
            } footer: {
                if let saveError {
                    SheetFailureLabel(saveError)
                } else {
                    Text("Values are kept in your Keychain.")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .formStyle(.grouped)
        .sheetTitle(isNew ? "Add Server" : "Edit Server")
        .frame(width: SheetLayout.width)
        .fixedSize(horizontal: false, vertical: true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    if hasChanges { confirmsDiscard = true } else { dismiss() }
                }
                .untinted()
                .accessibilityIdentifier("settings.mcp.sheet.cancel")
            }
            if !isNew {
                ToolbarItem(placement: .destructiveAction) {
                    Button("Remove Server", role: .destructive) { confirmsRemove = true }
                    .accessibilityIdentifier("settings.mcp.sheet.remove")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                // Stays enabled so a press with errors shows their notes, which save() does.
                Button(isNew ? "Add" : "Save", action: save)
                    .accessibilityIdentifier("settings.mcp.sheet.save")
            }
        }
        .sheetButtons()
        .confirmationDialog("Discard your changes?", isPresented: $confirmsDiscard) {
            Button("Discard Changes", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        }
        .confirmationDialog("Remove “\(draft.name.isEmpty ? String(localized: "Untitled") : draft.name)”?", isPresented: $confirmsRemove) {
            Button("Remove Server", role: .destructive) {
                store.remove(draft.id)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its values are deleted from your Keychain. Chats started afterwards no longer get this server.")
        }
    }

    private func variableRow(
        list: Binding<[MCPServerConfig.Variable]>,
        index: Int,
        variable: MCPServerConfig.Variable
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField("Name", text: list[index].name, prompt: Text(isCommand ? "Name" : "Header"))
                    .labelsHidden()
                    .font(.body.monospaced())
                    .accessibilityIdentifier("settings.mcp.sheet.variable.\(index).name")
                    .onChange(of: variable.name) { markEdited(.variable(variable.id)) }
                SecureField("Value", text: valueBinding(variable.id), prompt: Text("Value"))
                    .labelsHidden()
                    .accessibilityIdentifier("settings.mcp.sheet.variable.\(index).value")
                Button("Remove", systemImage: "minus.circle") {
                    values[variable.id] = nil
                    list.wrappedValue.removeAll { $0.id == variable.id }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(isCommand ? "Remove Variable" : "Remove Header")
                .accessibilityIdentifier("settings.mcp.sheet.variable.\(index).remove")
            }
            note(for: .variable(variable.id))
        }
    }

    private func valueBinding(_ id: MCPServerConfig.Variable.ID) -> Binding<String> {
        Binding(get: { values[id] ?? "" }, set: { values[id] = $0 })
    }

    /// Not shown until its field was edited or a save was tried, so an empty new form isn't
    /// covered in errors.
    @ViewBuilder
    private func note(for field: MCPServerConfig.Problem.Field) -> some View {
        if hasTriedToSave || edited.contains(field),
           let problem = problems.first(where: { $0.field == field }) {
            Text(Self.text(for: problem.kind))
                .font(.caption)
                .foregroundStyle(problem.severity == .error ? .red : .orange)
        }
    }

    static func text(for kind: MCPServerConfig.Problem.Kind) -> String {
        switch kind {
        case .emptyName: String(localized: "Enter a name.")
        case .duplicateName: String(localized: "Another server already has this name.")
        case .emptyCommand: String(localized: "Enter a command.")
        case .malformedArguments: String(localized: "This has an unclosed quote or a trailing backslash.")
        case .invalidURL: String(localized: "Enter an address that starts with http:// or https://.")
        case .credentialsInURL, .secretInQuery: String(localized: "This address seems to contain a token. Put it in a header instead.")
        case .emptyVariableName: String(localized: "Enter a name.")
        case .duplicateVariableName: String(localized: "Another entry has this name.")
        case .invalidHeaderName: String(localized: "A header name can't contain spaces or colons.")
        case .invalidEnvironmentName: String(localized: "A variable name can't contain spaces or =.")
        }
    }

    // `Field` is not Hashable, so this is a list and not a set.
    private func markEdited(_ field: MCPServerConfig.Problem.Field) {
        if !edited.contains(field) { edited.append(field) }
    }

    private func save() {
        hasTriedToSave = true
        guard !problems.contains(where: { $0.severity == .error }) else { return }
        do {
            try store.save(config, values: values)
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}

#if DEBUG
@MainActor
private func previewStore() -> MCPServerStore {
    let defaults = UserDefaults(suiteName: "ArchipelPreviewMCPSheet")!
    defaults.removePersistentDomain(forName: "ArchipelPreviewMCPSheet")
    return MCPServerStore(defaults: defaults, secrets: MemorySecretStore())
}

#Preview("Add") {
    MCPServerSheet(store: previewStore())
}

#Preview("Command, dark") {
    MCPServerSheet(store: previewStore(), server: MCPServerConfig(
        name: "Filesystem", transport: .stdio, command: "npx", arguments: "-y @acme/mcp \"my folder",
        variables: [.init(name: "API_KEY")]
    ))
    .preferredColorScheme(.dark)
}

#Preview("HTTP") {
    MCPServerSheet(store: previewStore(), server: MCPServerConfig(
        name: "Linear", transport: .http, url: "https://mcp.linear.app/mcp?token=abc",
        variables: [.init(name: "Authorization")]
    ))
}

#Preview("SSE, dark") {
    MCPServerSheet(store: previewStore(), server: MCPServerConfig(
        name: "Events", transport: .sse, url: "ftp://example.com"
    ))
    .preferredColorScheme(.dark)
}
#endif
