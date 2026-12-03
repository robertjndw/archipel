import Foundation

/// One MCP server the user defined in Settings, to be passed to chat agents. Only names are kept
/// here: the values of environment variables and headers are secrets and live in the Keychain
/// under `secretKey(for:)`, so this file can be saved, synced and logged without leaking them.
public struct MCPServerConfig: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    public var transport: Transport
    /// Stdio only.
    public var command: String
    /// Stdio only. One string as the user typed it, split like a shell would by `splitArguments`.
    public var arguments: String
    /// Http and sse only.
    public var url: String
    /// Environment variable names for stdio, header names for http and sse.
    public var variables: [Variable]

    public struct Variable: Codable, Equatable, Identifiable, Sendable {
        public var id: UUID
        public var name: String

        public init(id: UUID = UUID(), name: String = "") {
            self.id = id
            self.name = name
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        }
    }

    public enum Transport: String, Codable, Sendable, CaseIterable {
        case stdio, http, sse
    }

    public init(
        id: UUID = UUID(),
        name: String = "",
        isEnabled: Bool = true,
        transport: Transport = .stdio,
        command: String = "",
        arguments: String = "",
        url: String = "",
        variables: [Variable] = []
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.transport = transport
        self.command = command
        self.arguments = arguments
        self.url = url
        self.variables = variables
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        var enabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        // Read as a string so a transport from a later version doesn't fail the whole list. Such a
        // server is switched off rather than guessed at: running it as stdio could launch the
        // wrong thing.
        if let raw = try c.decodeIfPresent(String.self, forKey: .transport) {
            if let known = Transport(rawValue: raw) {
                transport = known
            } else {
                transport = .stdio
                enabled = false
            }
        } else {
            transport = .stdio
        }
        isEnabled = enabled
        command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
        arguments = try c.decodeIfPresent(String.self, forKey: .arguments) ?? ""
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        variables = try c.decodeIfPresent([Variable].self, forKey: .variables) ?? []
    }

    /// The Keychain account for the value of one variable. Keyed by ids rather than names so
    /// renaming a server or a variable keeps its secret.
    public func secretKey(for variable: Variable) -> String {
        "\(id.uuidString)/\(variable.id.uuidString)"
    }

    /// `arguments` as separate words, or nil when it is malformed (an unterminated quote or a
    /// trailing backslash), so a half-typed string is never launched.
    public var splitArguments: [String]? {
        ArgumentSplitter.isWellFormed(arguments) ? ArgumentSplitter.split(arguments) : nil
    }
}

// MARK: - Validation

extension MCPServerConfig {
    public struct Problem: Equatable, Sendable {
        public enum Field: Equatable, Sendable {
            case name, command, arguments, url
            case variable(Variable.ID)
        }

        public enum Severity: Equatable, Sendable {
            case error, warning
        }

        /// What is wrong; the UI turns it into text.
        public enum Kind: Equatable, Sendable {
            case emptyName
            case duplicateName
            case emptyCommand
            case malformedArguments
            case invalidURL
            /// The URL carries a user name or password.
            case credentialsInURL
            /// A query item whose name suggests a secret; the associated value is that name.
            case secretInQuery(String)
            case emptyVariableName
            case duplicateVariableName
            case invalidHeaderName
            case invalidEnvironmentName
        }

        public var serverID: UUID
        public var field: Field
        public var severity: Severity
        public var kind: Kind

        public init(serverID: UUID, field: Field, severity: Severity, kind: Kind) {
            self.serverID = serverID
            self.field = field
            self.severity = severity
            self.kind = kind
        }
    }

    /// Everything wrong with `servers`. Disabled servers are included, since enabling one later
    /// shouldn't be the first time its mistakes show.
    public static func problems(among servers: [MCPServerConfig]) -> [Problem] {
        var counts: [String: Int] = [:]
        for server in servers {
            counts[server.name.normalizedServerName, default: 0] += 1
        }
        return servers.flatMap { server in
            let taken = (counts[server.name.normalizedServerName] ?? 0) > 1
            return server.ownProblems(nameIsTaken: taken)
        }
    }

    /// The problems of this server, checked against the rest of the list; it never conflicts with
    /// its own entry there, so a list that still holds the unedited copy is fine to pass.
    public func problems(among others: [MCPServerConfig]) -> [Problem] {
        let key = name.normalizedServerName
        let taken = others.contains { $0.id != id && $0.name.normalizedServerName == key }
        return ownProblems(nameIsTaken: taken)
    }

    private func ownProblems(nameIsTaken: Bool) -> [Problem] {
        var found: [Problem] = []
        func add(_ field: Problem.Field, _ severity: Problem.Severity, _ kind: Problem.Kind) {
            found.append(Problem(serverID: id, field: field, severity: severity, kind: kind))
        }

        if name.normalizedServerName.isEmpty {
            add(.name, .error, .emptyName)
        } else if nameIsTaken {
            add(.name, .error, .duplicateName)
        }

        switch transport {
        case .stdio:
            if command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                add(.command, .error, .emptyCommand)
            }
            if splitArguments == nil {
                add(.arguments, .error, .malformedArguments)
            }
        case .http, .sse:
            if let components = Self.webComponents(of: url) {
                if components.user != nil || components.password != nil {
                    add(.url, .warning, .credentialsInURL)
                }
                for item in components.queryItems ?? [] where Self.looksSecret(item.name) {
                    add(.url, .warning, .secretInQuery(item.name))
                }
            } else {
                add(.url, .error, .invalidURL)
            }
        }

        let isHeader = transport != .stdio
        for variable in variables {
            let trimmed = variable.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                add(.variable(variable.id), .error, .emptyVariableName)
                continue
            }
            if isHeader {
                if variable.name.contains(where: { $0.isWhitespace || $0 == ":" }) {
                    add(.variable(variable.id), .error, .invalidHeaderName)
                }
            } else if variable.name.contains(where: { $0.isWhitespace || $0 == "=" }) {
                add(.variable(variable.id), .error, .invalidEnvironmentName)
            }
            // Header names are case-insensitive on the wire; environment names are not.
            let same = variables.filter {
                isHeader ? $0.name.caseInsensitiveCompare(variable.name) == .orderedSame : $0.name == variable.name
            }
            if same.count > 1 {
                add(.variable(variable.id), .error, .duplicateVariableName)
            }
        }
        return found
    }

    private static func webComponents(of text: String) -> URLComponents? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty
        else { return nil }
        return components
    }

    private static func looksSecret(_ queryName: String) -> Bool {
        let lowered = queryName.lowercased()
        return ["token", "key", "secret"].contains { lowered.contains($0) }
    }
}

private extension String {
    var normalizedServerName: String {
        trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
