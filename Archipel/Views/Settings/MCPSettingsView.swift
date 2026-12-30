import ArchipelCore
import SwiftUI
import UISupport

/// Defines MCP servers once, for the chats of every agent.
struct MCPSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var sheet: SheetTarget?
    @State private var removing: MCPServerConfig?

    private struct SheetTarget: Identifiable {
        var id: UUID
        var server: MCPServerConfig?
    }

    var body: some View {
        let store = model.mcpServers
        let problems = MCPServerConfig.problems(among: store.servers)
        Form {
            Section {
                if store.servers.isEmpty {
                    Text("No servers yet").foregroundStyle(.secondary)
                }
                ForEach(store.servers) { server in
                    row(server, store: store, problems: problems.filter { $0.serverID == server.id })
                }
                Button("Add Server…", systemImage: "plus") {
                    sheet = SheetTarget(id: UUID(), server: nil)
                }
                .accessibilityIdentifier("settings.mcp.add")
            } header: {
                Text("Servers")
            } footer: {
                Text(footer)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .motion(Motion.disclosure, value: store.servers.map(\.id))
        .formStyle(.grouped)
        .sheet(item: $sheet) { target in
            MCPServerSheet(store: store, server: target.server)
        }
        .confirmationDialog(
            "Remove “\(removing.map { $0.name.isEmpty ? String(localized: "Untitled") : $0.name } ?? String(localized: "server"))”?",
            isPresented: Binding { removing != nil } set: { if !$0 { removing = nil } },
            presenting: removing
        ) { server in
            Button("Remove Server", role: .destructive) { store.remove(server.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Its values are deleted from your Keychain. Chats started afterwards no longer get this server.")
        }
    }

    private var footer: String {
        let chats = model.settings.remoteMachinesEnabled
            ? String(localized: "Archipel passes these servers to chats of every agent, except in projects on another machine.")
            : String(localized: "Archipel passes these servers to chats of every agent.")
        return chats + " " + String(localized: "Servers from an agent's own configuration keep working and don't need to be added here. Changes apply to chats started or restarted afterwards. Terminal sessions use the agent's own configuration.")
    }

    private func row(
        _ server: MCPServerConfig,
        store: MCPServerStore,
        problems: [MCPServerConfig.Problem]
    ) -> some View {
        let firstError = problems.first { $0.severity == .error }
        let isOn = Binding(
            get: { server.isEnabled && firstError == nil },
            set: { store.setEnabled($0, for: server.id) }
        )
        return HStack {
            Toggle(isOn: isOn) {
                Text(server.name.isEmpty ? String(localized: "Untitled") : server.name)
                Text(Self.summary(of: server)).lineLimit(1).truncationMode(.middle)
                if let firstError {
                    Text(MCPServerSheet.text(for: firstError.kind)).foregroundStyle(.orange)
                } else if let hint = unavailableHint(for: server) {
                    Text(hint).foregroundStyle(.orange)
                }
            }
            .disabled(firstError != nil)
            .accessibilityIdentifier("settings.mcp.server.\(server.name)")
            Button("Edit…") { sheet = SheetTarget(id: server.id, server: server) }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("settings.mcp.server.\(server.name).edit")
        }
        .contextMenu {
            Button("Edit…") { sheet = SheetTarget(id: server.id, server: server) }
            Button("Duplicate") { store.duplicate(server.id) }
            Button("Remove…", role: .destructive) { removing = server }
        }
    }

    /// Names the agents known not to take this server's transport, from what their chats reported.
    private func unavailableHint(for server: MCPServerConfig) -> String? {
        let label: String
        let accepts: (AgentChatFacts.Facts) -> Bool
        switch server.transport {
        case .stdio: return nil
        case .http: (label, accepts) = ("HTTP", \.acceptsMCPHTTP)
        case .sse: (label, accepts) = ("SSE", \.acceptsMCPSSE)
        }
        let names = model.agentRegistry.adapters
            .filter { adapter in model.chatFacts.facts[adapter.id].map { !accepts($0) } ?? false }
            .map(\.displayName)
        guard !names.isEmpty else { return nil }
        guard names.count > 1 else { return String(localized: "Not available in \(names[0]), which doesn't support \(label).") }
        return String(localized: "Not available in \(names.formatted(.list(type: .and))), which don't support \(label).")
    }

    private static func summary(of server: MCPServerConfig) -> String {
        switch server.transport {
        case .stdio:
            let words = [server.command, server.arguments]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return String(localized: "Command · \(words.joined(separator: " "))")
        case .http, .sse:
            let label = server.transport == .http ? "HTTP" : "SSE"
            let host = URLComponents(string: server.url.trimmingCharacters(in: .whitespacesAndNewlines))?.host
            return "\(label) · \(host ?? server.url)"
        }
    }
}

#if DEBUG
@MainActor
private func previewModel(populated: Bool) -> AppModel {
    let model = AppModel.preview()
    guard populated else { return model }
    let servers = [
        MCPServerConfig(name: "Filesystem", command: "npx", arguments: "-y @acme/mcp-server-filesystem ~/Projects"),
        MCPServerConfig(name: "Linear", transport: .http, url: "https://mcp.linear.app/mcp"),
        MCPServerConfig(name: "Events", isEnabled: false, transport: .sse, url: "https://events.example.com/sse"),
        MCPServerConfig(name: "Broken", transport: .http, url: "not a url"),
    ]
    for server in servers { try? model.mcpServers.save(server, values: [:]) }
    return model
}

#Preview("Empty") {
    MCPSettingsView().environment(previewModel(populated: false))
}

#Preview("Servers") {
    MCPSettingsView().environment(previewModel(populated: true))
}

#Preview("Servers, dark") {
    MCPSettingsView().environment(previewModel(populated: true)).preferredColorScheme(.dark)
}
#endif
