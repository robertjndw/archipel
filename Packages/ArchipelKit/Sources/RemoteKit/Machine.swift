import Foundation

/// Another computer the user can keep projects on.
public struct Machine: Codable, Identifiable, Hashable, Sendable {
    /// Where Claude's own process runs for projects on this machine.
    public enum ClaudeLocation: String, Codable, Sendable, CaseIterable {
        case machine, thisMac
    }

    public let id: UUID
    public var name: String
    public var destination: SSHDestination
    public var claudeRunsOn: ClaudeLocation

    public init(id: UUID = UUID(), name: String, destination: SSHDestination, claudeRunsOn: ClaudeLocation = .machine) {
        self.id = id
        self.name = name
        self.destination = destination
        self.claudeRunsOn = claudeRunsOn
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        destination = try container.decode(SSHDestination.self, forKey: .destination)
        // A value from a newer version must not make the machine disappear.
        claudeRunsOn = container.lenient(.claudeRunsOn) ?? .machine
    }
}

/// What the user would type after `ssh`: an alias, a host, `user@host` or `ssh://user@host:port`.
/// A value of this type is safe to hand to ssh as an argument.
public struct SSHDestination: Hashable, Sendable, Codable, CustomStringConvertible {
    public let text: String
    public var description: String { text }

    /// Nil for anything ssh could take for an option, and for whitespace and control characters,
    /// which no destination has and which would hide what is really being connected to.
    public init?(_ text: String) {
        guard !text.isEmpty, text.utf8.count <= 512, !text.hasPrefix("-") else { return nil }
        let isPlain = text.unicodeScalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator, .surrogate, .unassigned: false
            default: !scalar.properties.isWhitespace
            }
        }
        guard isPlain else { return nil }

        var rest = text[...]
        if let scheme = text.range(of: "://") {
            guard text[..<scheme.lowerBound].lowercased() == "ssh" else { return nil }
            rest = text[scheme.upperBound...]
        }
        // ssh splits at the last @, since a user name can contain one.
        let host = rest.lastIndex(of: "@").map { rest[rest.index(after: $0)...] } ?? rest
        guard !host.isEmpty, !host.hasPrefix("-"), !rest.hasPrefix("@"), !rest.hasPrefix("-") else { return nil }
        self.text = text
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let destination = SSHDestination(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ssh destination")
        }
        self = destination
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }
}
