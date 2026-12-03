import Foundation

// MARK: - session/list

/// Parameters of `session/list`. Only when the agent advertises `sessionCapabilities.list`.
public struct ListSessionsRequest: Sendable, Hashable, Codable {
    /// Only sessions started in this absolute directory; nil for every session the agent keeps.
    public var cwd: String?
    /// `nextCursor` of the previous page.
    public var cursor: String?

    public init(cwd: String? = nil, cursor: String? = nil) {
        self.cwd = cwd
        self.cursor = cursor
    }
}

public struct ListSessionsResponse: Sendable, Hashable, Codable {
    public var sessions: [SessionInfo]
    /// Present when there is another page. Opaque, and not promised to outlive the agent process
    /// that handed it out.
    public var nextCursor: String?
    public var meta: JSONValue?

    public init(sessions: [SessionInfo], nextCursor: String? = nil, meta: JSONValue? = nil) {
        self.sessions = sessions
        self.nextCursor = nextCursor
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case sessions, nextCursor
        case meta = "_meta"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // One conversation the agent describes oddly must not hide all the others.
        sessions = container.lossyArray(SessionInfo.self, forKey: .sessions) ?? []
        nextCursor = container.lenient(String.self, forKey: .nextCursor).flatMap { $0.isEmpty ? nil : $0 }
        meta = container.lenient(JSONValue.self, forKey: .meta)
    }
}

/// One conversation from `session/list`.
public struct SessionInfo: Sendable, Hashable, Codable, Identifiable {
    public var sessionId: String
    /// The absolute directory the conversation was started in.
    public var cwd: String
    public var additionalDirectories: [String]
    public var title: String?
    /// ISO 8601 as the agent sent it. `updatedDate` is the parsed form.
    public var updatedAt: String?
    public var meta: JSONValue?

    public var id: String { sessionId }

    public init(
        sessionId: String,
        cwd: String,
        additionalDirectories: [String] = [],
        title: String? = nil,
        updatedAt: String? = nil,
        meta: JSONValue? = nil
    ) {
        self.sessionId = sessionId
        self.cwd = cwd
        self.additionalDirectories = additionalDirectories
        self.title = title
        self.updatedAt = updatedAt
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId, cwd, additionalDirectories, title, updatedAt
        case meta = "_meta"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        cwd = try container.decode(String.self, forKey: .cwd)
        additionalDirectories = container.lossyArray(String.self, forKey: .additionalDirectories) ?? []
        title = container.lenient(String.self, forKey: .title)
        updatedAt = container.lenient(String.self, forKey: .updatedAt)
        meta = container.lenient(JSONValue.self, forKey: .meta)
    }

    /// When the conversation last changed; nil when the agent sent no time or one that is not
    /// ISO 8601. Agents write it both with and without fractional seconds.
    public var updatedDate: Date? {
        updatedAt.flatMap(Self.parseDate)
    }

    static func parseDate(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if let date = try? Date(trimmed, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return date }
        return try? Date(trimmed, strategy: Date.ISO8601FormatStyle())
    }
}

// MARK: - session/delete

/// Parameters of `session/delete`. Only when the agent advertises `sessionCapabilities.delete`.
public struct DeleteSessionRequest: Sendable, Hashable, Codable {
    public var sessionId: String

    public init(sessionId: String) {
        self.sessionId = sessionId
    }
}
