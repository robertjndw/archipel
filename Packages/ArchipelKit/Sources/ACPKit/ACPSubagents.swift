import Foundation

// Subagents as the protocol exposes them: child sessions that the agent creates and owns. A
// child is announced with `subagent_update` on its parent, then sends its own updates and
// requests under its own session id. Only sent to a client that advertised `subagents`.

/// Why a child's foreground work stopped: one of the turn's stop reasons, or `error`.
public enum SubagentStopReason: OpenStringEnum {
    case endTurn
    case maxTokens
    case maxTurnRequests
    case refusal
    case cancelled
    case error
    /// Kept as sent: an unrecognized reason does not mean the work ended badly.
    case unknown(String)

    public init(rawString: String) {
        switch rawString {
        case "end_turn": self = .endTurn
        case "max_tokens": self = .maxTokens
        case "max_turn_requests": self = .maxTurnRequests
        case "refusal": self = .refusal
        case "cancelled": self = .cancelled
        case "error": self = .error
        default: self = .unknown(rawString)
        }
    }

    public var rawString: String {
        switch self {
        case .endTurn: "end_turn"
        case .maxTokens: "max_tokens"
        case .maxTurnRequests: "max_turn_requests"
        case .refusal: "refusal"
        case .cancelled: "cancelled"
        case .error: "error"
        case let .unknown(value): value
        }
    }
}

/// A child's foreground state, as its parent last reported it. Each report replaces the last
/// one whole; `idle` does not end the child, and the parent can give it more work.
public enum SubagentState: Sendable, Hashable, Codable {
    case running
    /// Blocked on the user, such as a permission request of its own.
    case requiresAction
    /// Not working. `stopReason` is nil when none was reported; `error` is the failure when the
    /// reason is `error` and the agent said what it was.
    case idle(stopReason: SubagentStopReason?, error: JSONRPCError?)
    /// The agent can no longer tell what the child is doing. Not an outcome: the child's open
    /// calls and requests stay as they are.
    case unknown
    /// A state this client does not know, with the whole object as sent. Values starting with
    /// `_` are an agent's own.
    case other(String, raw: JSONValue)

    private enum CodingKeys: String, CodingKey { case state, stopReason, error }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let state = try container.decode(String.self, forKey: .state)
        switch state {
        case "running": self = .running
        case "requires_action": self = .requiresAction
        case "unknown": self = .unknown
        case "idle":
            self = .idle(
                stopReason: container.lenient(SubagentStopReason.self, forKey: .stopReason),
                error: container.lenient(JSONRPCError.self, forKey: .error)
            )
        default:
            self = .other(state, raw: try JSONValue(from: decoder))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        if case let .other(_, raw) = self {
            return try raw.encode(to: encoder)
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .running: try container.encode("running", forKey: .state)
        case .requiresAction: try container.encode("requires_action", forKey: .state)
        case .unknown: try container.encode("unknown", forKey: .state)
        case let .idle(stopReason, error):
            try container.encode("idle", forKey: .state)
            try container.encodeIfPresent(stopReason, forKey: .stopReason)
            try container.encodeIfPresent(error, forKey: .error)
        case .other:
            break
        }
    }

    /// Work is confirmed to be going on: running, or waiting on the user.
    public var isWorking: Bool {
        switch self {
        case .running, .requiresAction: true
        case .idle, .unknown, .other: false
        }
    }
}

/// What the client may send for one child. `cancel` permits `session/cancel` for it and is the
/// only one defined; everything else stays forbidden for a child.
public struct SubagentCapabilities: Sendable, Hashable, Codable {
    public var cancel: Bool
    public var meta: JSONValue?

    public init(cancel: Bool = false, meta: JSONValue? = nil) {
        self.cancel = cancel
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case cancel
        case meta = "_meta"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // An object, `{}` included, permits it; omitted or null means unsupported, not unchanged.
        cancel = container.capability(.cancel)
        meta = container.lenient(JSONValue.self, forKey: .meta)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if cancel { try container.encode(JSONValue.object([:]), forKey: .cancel) }
        try container.encodeIfPresent(meta, forKey: .meta)
    }
}

/// `subagent_update`, sent on the parent: the first one for a `sessionId` announces the child,
/// later ones patch it. Every field but `sessionId` is a patch: omitted keeps, null clears, a
/// value replaces the whole previous one.
public struct SubagentUpdate: Sendable, Hashable, Codable {
    /// The child's session id. The update's own outer session id names the parent.
    public var sessionId: String
    public var title: Patch<String>
    public var description: Patch<String>
    /// Absolute. Cleared or never sent, the child works where its parent does.
    public var cwd: Patch<String>
    public var additionalDirectories: Patch<[String]>
    /// Null permits nothing, the same as never sent.
    public var capabilities: Patch<SubagentCapabilities>
    /// Null leaves the state unconfirmed, which is not idle.
    public var state: Patch<SubagentState>
    public var meta: JSONValue?

    public init(
        sessionId: String,
        title: Patch<String> = .unchanged,
        description: Patch<String> = .unchanged,
        cwd: Patch<String> = .unchanged,
        additionalDirectories: Patch<[String]> = .unchanged,
        capabilities: Patch<SubagentCapabilities> = .unchanged,
        state: Patch<SubagentState> = .unchanged,
        meta: JSONValue? = nil
    ) {
        self.sessionId = sessionId
        self.title = title
        self.description = description
        self.cwd = cwd
        self.additionalDirectories = additionalDirectories
        self.capabilities = capabilities
        self.state = state
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId, title, description, cwd, additionalDirectories, capabilities, state
        case meta = "_meta"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        title = container.patch(String.self, forKey: .title)
        description = container.patch(String.self, forKey: .description)
        cwd = container.patch(String.self, forKey: .cwd)
        additionalDirectories = container.lossyPatch(String.self, forKey: .additionalDirectories)
        capabilities = container.patch(SubagentCapabilities.self, forKey: .capabilities)
        state = container.patch(SubagentState.self, forKey: .state)
        meta = container.lenient(JSONValue.self, forKey: .meta)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sessionId, forKey: .sessionId)
        try container.encode(title, forKey: .title)
        try container.encode(description, forKey: .description)
        try container.encode(cwd, forKey: .cwd)
        try container.encode(additionalDirectories, forKey: .additionalDirectories)
        try container.encode(capabilities, forKey: .capabilities)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(meta, forKey: .meta)
    }
}

/// `session_message`: a message one session sent another, as seen in the transcript of the
/// session the update is for. An upsert by `messageId`; the other fields are patches.
public struct SessionMessage: Sendable, Hashable, Codable {
    /// Its id in this session's transcript.
    public var messageId: String
    public var senderSessionId: Patch<String>
    public var recipientSessionId: Patch<String>
    /// On the recipient's copy, the id of the sender's copy.
    public var senderMessageId: Patch<String>
    /// On the sender's copy, the id of the recipient's copy.
    public var recipientMessageId: Patch<String>
    /// A non-empty list replaces the content; null or an empty list clears it.
    public var content: Patch<[ContentBlock]>
    public var meta: JSONValue?

    public init(
        messageId: String,
        senderSessionId: Patch<String> = .unchanged,
        recipientSessionId: Patch<String> = .unchanged,
        senderMessageId: Patch<String> = .unchanged,
        recipientMessageId: Patch<String> = .unchanged,
        content: Patch<[ContentBlock]> = .unchanged,
        meta: JSONValue? = nil
    ) {
        self.messageId = messageId
        self.senderSessionId = senderSessionId
        self.recipientSessionId = recipientSessionId
        self.senderMessageId = senderMessageId
        self.recipientMessageId = recipientMessageId
        self.content = content
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case messageId, senderSessionId, recipientSessionId, senderMessageId, recipientMessageId, content
        case meta = "_meta"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        messageId = try container.decode(String.self, forKey: .messageId)
        senderSessionId = container.patch(String.self, forKey: .senderSessionId)
        recipientSessionId = container.patch(String.self, forKey: .recipientSessionId)
        senderMessageId = container.patch(String.self, forKey: .senderMessageId)
        recipientMessageId = container.patch(String.self, forKey: .recipientMessageId)
        content = container.lossyPatch(ContentBlock.self, forKey: .content)
        meta = container.lenient(JSONValue.self, forKey: .meta)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(messageId, forKey: .messageId)
        try container.encode(senderSessionId, forKey: .senderSessionId)
        try container.encode(recipientSessionId, forKey: .recipientSessionId)
        try container.encode(senderMessageId, forKey: .senderMessageId)
        try container.encode(recipientMessageId, forKey: .recipientMessageId)
        try container.encode(content, forKey: .content)
        try container.encodeIfPresent(meta, forKey: .meta)
    }
}

/// `session_message_chunk`: one block appended to a session message. Who sent it comes from the
/// `session_message` upserts, which can arrive before, between or after the chunks.
public struct SessionMessageChunk: Sendable, Hashable, Codable {
    public var messageId: String
    public var content: ContentBlock
    public var meta: JSONValue?

    public init(messageId: String, content: ContentBlock, meta: JSONValue? = nil) {
        self.messageId = messageId
        self.content = content
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case messageId, content
        case meta = "_meta"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        messageId = try container.decode(String.self, forKey: .messageId)
        content = try container.decode(ContentBlock.self, forKey: .content)
        meta = container.lenient(JSONValue.self, forKey: .meta)
    }
}
