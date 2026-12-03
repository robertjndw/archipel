import ACPKit
import ArchipelCore
import ChatUI
import Foundation
import Observation

/// The MCP servers the user defined in Settings. The list is kept in UserDefaults; the values of
/// environment variables and headers are secrets and go to a `SecretStore`.
@MainActor @Observable
final class MCPServerStore {
    private(set) var servers: [MCPServerConfig] {
        didSet { defaults.set(try? JSONEncoder().encode(servers), forKey: Key.servers) }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let secretStore: any SecretStore
    @ObservationIgnored private var cache: [String: String]?

    private enum Key {
        static let servers = "settings.mcpServers"
    }

    init(defaults: UserDefaults = .standard, secrets: any SecretStore) {
        self.defaults = defaults
        secretStore = secrets
        servers = defaults.data(forKey: Key.servers)
            .flatMap { try? JSONDecoder().decode([MCPServerConfig].self, from: $0) } ?? []
    }

    /// What an agent is given: the enabled, valid servers in list order, minus any whose name an
    /// earlier one already took. Reads the Keychain, so call it when a session opens and not before.
    func wireServers() -> [MCPServer] {
        var names: Set<String> = []
        return servers.compactMap { config in
            guard let server = MCPServer(config, values: Dictionary(config.variables.map { ($0.id, value(for: $0, of: config)) }, uniquingKeysWith: { first, _ in first })),
                  let name = server.name,
                  names.insert(name.lowercased()).inserted
            else { return nil }
            return server
        }
    }

    func server(_ id: MCPServerConfig.ID) -> MCPServerConfig? {
        servers.first { $0.id == id }
    }

    /// Read on first need, so opening Settings on another pane never asks the Keychain.
    func value(for variable: MCPServerConfig.Variable, of server: MCPServerConfig) -> String {
        loadedSecrets()[server.secretKey(for: variable)] ?? ""
    }

    /// Writes the secrets first and the list after, so a Keychain failure leaves both untouched.
    func save(_ server: MCPServerConfig, values: [MCPServerConfig.Variable.ID: String]) throws {
        var secrets = try freshSecrets()
        let prefix = "\(server.id.uuidString)/"
        secrets = secrets.filter { !$0.key.hasPrefix(prefix) }
        for variable in server.variables {
            if let value = values[variable.id], !value.isEmpty {
                secrets[server.secretKey(for: variable)] = value
            }
        }
        try secretStore.save(secrets)
        cache = secrets
        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            servers[index] = server
        } else {
            servers.append(server)
        }
    }

    func remove(_ id: MCPServerConfig.ID) {
        guard servers.contains(where: { $0.id == id }) else { return }
        // A failed Keychain write leaves an orphaned secret, which is harmless and unreachable
        // once its server is gone, so it must not keep the server in the list.
        if var secrets = try? freshSecrets() {
            let prefix = "\(id.uuidString)/"
            let kept = secrets.filter { !$0.key.hasPrefix(prefix) }
            if kept.count != secrets.count {
                secrets = kept
                if (try? secretStore.save(secrets)) != nil { cache = secrets }
            }
        }
        servers.removeAll { $0.id == id }
    }

    @discardableResult
    func duplicate(_ id: MCPServerConfig.ID) -> MCPServerConfig? {
        guard let original = server(id) else { return nil }
        var copy = original
        copy.id = UUID()
        copy.name = Self.copyName(of: original.name, among: servers)
        copy.variables = original.variables.map { MCPServerConfig.Variable(name: $0.name) }
        var values: [MCPServerConfig.Variable.ID: String] = [:]
        for (old, new) in zip(original.variables, copy.variables) {
            values[new.id] = value(for: old, of: original)
        }
        do {
            try save(copy, values: values)
        } catch {
            return nil
        }
        return copy
    }

    func setEnabled(_ isEnabled: Bool, for id: MCPServerConfig.ID) {
        guard let index = servers.firstIndex(where: { $0.id == id }), servers[index].isEnabled != isEnabled else { return }
        servers[index].isEnabled = isEnabled
    }

    private static func copyName(of name: String, among servers: [MCPServerConfig]) -> String {
        let taken = Set(servers.map { $0.name.lowercased() })
        var candidate = "\(name) copy"
        var number = 2
        while taken.contains(candidate.lowercased()) {
            candidate = "\(name) copy \(number)"
            number += 1
        }
        return candidate
    }

    private func loadedSecrets() -> [String: String] {
        if let cache { return cache }
        // A failed read shows as empty values. It is not cached, so the next ask tries again.
        guard let loaded = try? secretStore.load() else { return [:] }
        cache = loaded
        return loaded
    }

    /// Read again for a write, so a failed earlier read never turns into overwriting what is stored.
    private func freshSecrets() throws -> [String: String] {
        let loaded = try secretStore.load()
        cache = loaded
        return loaded
    }
}
