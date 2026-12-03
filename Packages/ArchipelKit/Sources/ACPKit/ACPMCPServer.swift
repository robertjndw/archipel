import Foundation

/// An MCP server the agent should connect to, as `session/new`, `session/load` and `session/resume`
/// carry it. Env and header values are secrets: nothing here prints them, in a description, a
/// debug dump or a failed test's output.
public enum MCPServer: Sendable, Hashable, Codable {
    case stdio(name: String, command: String, args: [String], env: [NameValue])
    case http(name: String, url: String, headers: [NameValue])
    case sse(name: String, url: String, headers: [NameValue])
    /// A shape this client does not know, kept as it came and never sent.
    case unknown(JSONValue)

    /// An environment variable or an HTTP header.
    public struct NameValue: Sendable, Hashable, Codable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        public var name: String
        public var value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }

        public var description: String { "\(name)=<redacted>" }
        public var debugDescription: String { description }
        public var customMirror: Mirror { Mirror(self, children: ["name": name, "value": "<redacted>"], displayStyle: .struct) }
    }

    public var name: String? {
        switch self {
        case let .stdio(name, _, _, _), let .http(name, _, _), let .sse(name, _, _): name
        case .unknown: nil
        }
    }

    private enum CodingKeys: String, CodingKey { case type, name, command, args, env, url, headers }

    public init(from decoder: any Decoder) throws {
        let raw = try JSONValue(from: decoder)
        if let server = Self.decoded(from: decoder) {
            self = server
        } else {
            self = .unknown(raw)
        }
    }

    private static func decoded(from decoder: any Decoder) -> MCPServer? {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self),
              let name = try? c.decode(String.self, forKey: .name)
        else { return nil }
        let type = try? c.decodeIfPresent(String.self, forKey: .type)
        switch type {
        case .none:
            guard let command = try? c.decode(String.self, forKey: .command),
                  let args = try? c.decode([String].self, forKey: .args),
                  let env = try? c.decode([NameValue].self, forKey: .env)
            else { return nil }
            return .stdio(name: name, command: command, args: args, env: env)
        case "http", "sse":
            guard let url = try? c.decode(String.self, forKey: .url),
                  let headers = try? c.decode([NameValue].self, forKey: .headers)
            else { return nil }
            return type == "http" ? .http(name: name, url: url, headers: headers) : .sse(name: name, url: url, headers: headers)
        default:
            return nil
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case let .stdio(name, command, args, env):
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(name, forKey: .name)
            try c.encode(command, forKey: .command)
            try c.encode(args, forKey: .args)
            try c.encode(env, forKey: .env)
        case let .http(name, url, headers):
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode("http", forKey: .type)
            try c.encode(name, forKey: .name)
            try c.encode(url, forKey: .url)
            try c.encode(headers, forKey: .headers)
        case let .sse(name, url, headers):
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode("sse", forKey: .type)
            try c.encode(name, forKey: .name)
            try c.encode(url, forKey: .url)
            try c.encode(headers, forKey: .headers)
        case let .unknown(value):
            try value.encode(to: encoder)
        }
    }

    /// Splits `servers` into what the agent accepts and what it does not. Stdio is mandatory for
    /// every agent; http and sse need the matching capability.
    public static func supported(
        _ servers: [MCPServer],
        by capabilities: AgentCapabilities.MCP
    ) -> (sent: [MCPServer], skipped: [MCPServer]) {
        var sent: [MCPServer] = []
        var skipped: [MCPServer] = []
        for server in servers {
            let accepted = switch server {
            case .stdio: true
            case .http: capabilities.http
            case .sse: capabilities.sse
            case .unknown: false
            }
            if accepted { sent.append(server) } else { skipped.append(server) }
        }
        return (sent, skipped)
    }
}

extension MCPServer: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        switch self {
        case let .stdio(name, _, _, _): "stdio server \(name)"
        case let .http(name, _, _): "http server \(name)"
        case let .sse(name, _, _): "sse server \(name)"
        case .unknown: "unknown server"
        }
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .enum) }
}
