import Foundation

/// Optional parts of the protocol a client can handle. `ACPClient.initialize` turns them into the
/// capabilities it advertises.
public struct ClientFeatures: OptionSet, Sendable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// `elicitation/create` in form mode.
    public static let elicitationForm = ClientFeatures(rawValue: 1 << 0)
    /// `elicitation/create` in URL mode.
    public static let elicitationURL = ClientFeatures(rawValue: 1 << 1)
    public static let subagents = ClientFeatures(rawValue: 1 << 2)
    /// `plan_update` and `plan_removed`.
    public static let plans = ClientFeatures(rawValue: 1 << 3)
    public static let notices = ClientFeatures(rawValue: 1 << 4)
    public static let compaction = ClientFeatures(rawValue: 1 << 5)
    public static let booleanConfigOptions = ClientFeatures(rawValue: 1 << 6)
    /// A draft of the protocol, which may still change.
    public static let promptSuggestions = ClientFeatures(rawValue: 1 << 7)

    /// What the app's chats handle. A feature joins only once it works end to end: an agent that
    /// sees one advertised may stop sending the older form the app would otherwise show.
    public static let chat: ClientFeatures = [.booleanConfigOptions, .notices, .compaction, .plans, .elicitationForm, .elicitationURL, .promptSuggestions]
}

/// The typed ACP client the app talks to: one agent process, any number of sessions.
///
/// Everything the agent sends arrives through `events`, in wire order. Read it from one task for
/// the client's whole life; prompt results come through it too.
public final class ACPClient: Sendable {
    public static let protocolVersion = 1

    public let connection: ACPConnection

    public var events: AsyncStream<ACPEvent> { connection.events }

    /// `cancellationGrace` is how long a request whose task was cancelled waits for the agent to
    /// answer the `$/cancel_request` before it fails on its own.
    public init(transport: any ACPTransport, limits: ACPLimits = .local, cancellationGrace: Duration = .seconds(2)) {
        connection = ACPConnection(transport: transport, limits: limits, cancellationGrace: cancellationGrace)
    }

    /// Goes on with the agent process `recording` was made with; see `ACPConnection`. Don't call
    /// `initialize` or open a session on it: the recording says how that went.
    public init(continuing recording: ACPRecording, limits: ACPLimits = .local, cancellationGrace: Duration = .seconds(2)) {
        connection = ACPConnection(continuing: recording, limits: limits, cancellationGrace: cancellationGrace)
    }

    /// Brings the pipe to the agent of `init(continuing:)`; see `ACPConnection.attach(_:backlog:)`.
    public func attach(_ transport: any ACPTransport, backlog: Int = 0) async {
        await connection.attach(transport, backlog: backlog)
    }

    /// Negotiates the protocol. Throws `ACPError.unsupportedProtocolVersion` when the agent
    /// answers with a version other than 1; the caller should then shut the agent down.
    ///
    /// `rendersTerminalOutput` asks the agent to report a command's output and exit in a tool
    /// call's `_meta` (`terminal_output`, `terminal_exit`), as Zed's clients do. Claude's agent
    /// then also reports when a command it left running in the background exits, which it
    /// otherwise never says.
    ///
    /// `features` are what the caller can show beyond the basics. Agents change what they send
    /// once a feature is advertised, so pass only what is handled end to end.
    public func initialize(
        clientInfo: Implementation,
        rendersTerminalOutput: Bool = false,
        features: ClientFeatures = []
    ) async throws -> InitializeResponse {
        let params = InitializeRequest(
            protocolVersion: Self.protocolVersion,
            clientCapabilities: Self.capabilities(for: features, rendersTerminalOutput: rendersTerminalOutput),
            clientInfo: clientInfo
        )
        // Before the request goes out: an agent may ask the moment it knows it can.
        await connection.acceptElicitations(form: features.contains(.elicitationForm), url: features.contains(.elicitationURL))
        let response = try await connection.request(ACPMethod.initialize, params: params, returning: InitializeResponse.self)
        guard response.protocolVersion == Self.protocolVersion else {
            throw ACPError.unsupportedProtocolVersion(response.protocolVersion)
        }
        return response
    }

    /// The one place features become wire capabilities.
    static func capabilities(for features: ClientFeatures, rendersTerminalOutput: Bool) -> ClientCapabilities {
        ClientCapabilities(
            // Files and terminals stay with the agent. Terminal sign-in is something the app can run.
            fs: .init(), terminal: false, auth: .init(terminal: true),
            session: .init(
                compaction: features.contains(.compaction),
                notices: features.contains(.notices),
                booleanConfigOptions: features.contains(.booleanConfigOptions),
                promptSuggestions: features.contains(.promptSuggestions)
            ),
            subagents: features.contains(.subagents),
            plan: features.contains(.plans),
            elicitation: .init(form: features.contains(.elicitationForm), url: features.contains(.elicitationURL)),
            meta: rendersTerminalOutput ? ["terminal_output": true] : nil
        )
    }

    /// Runs an agent-type auth method.
    public func authenticate(methodId: String) async throws {
        _ = try await connection.request(ACPMethod.authenticate, params: AuthenticateRequest(methodId: methodId), returning: EmptyResult.self)
    }

    /// Starts a session in `cwd`, an absolute path. May fail with `isAuthenticationRequired`.
    public func newSession(cwd: String, mcpServers: [MCPServer] = [], meta: JSONValue? = nil) async throws -> NewSessionResponse {
        try await connection.request(ACPMethod.sessionNew, params: NewSessionRequest(cwd: cwd, mcpServers: mcpServers, meta: meta), returning: NewSessionResponse.self)
    }

    /// Reopens a session with its history, which the agent replays as updates before answering.
    /// Only when the agent advertises `loadSession`. `events` brackets the replay with
    /// `.replayStarted` and `.sessionLoaded`; go by those, since this method can return before
    /// the last replayed update is read.
    public func loadSession(id: String, cwd: String, mcpServers: [MCPServer] = [], meta: JSONValue? = nil) async throws -> SessionSetup {
        try await connection.loadSession(ExistingSessionRequest(sessionId: id, cwd: cwd, mcpServers: mcpServers, meta: meta))
    }

    /// Reopens a session without replaying its history. Only when the agent advertises
    /// `sessionCapabilities.resume`.
    public func resumeSession(id: String, cwd: String, mcpServers: [MCPServer] = [], meta: JSONValue? = nil) async throws -> SessionSetup {
        try await connection.request(ACPMethod.sessionResume, params: ExistingSessionRequest(sessionId: id, cwd: cwd, mcpServers: mcpServers, meta: meta), returning: SessionSetup.self)
    }

    /// Ends a session on the agent's side. Only when the agent advertises `sessionCapabilities.close`.
    public func closeSession(id: String) async throws {
        do {
            _ = try await connection.request(ACPMethod.sessionClose, params: SessionIdParams(sessionId: id), returning: EmptyResult.self)
        } catch let error as ACPError where error.code == JSONRPCError.resourceNotFound {
            // Already gone, which is what closing wanted.
        }
    }

    /// One page of the conversations the agent keeps, newest first as the agent orders them.
    /// Only when the agent advertises `sessionCapabilities.list`. May fail with
    /// `isAuthenticationRequired`.
    public func listSessions(cwd: String? = nil, cursor: String? = nil) async throws -> ListSessionsResponse {
        try await connection.request(ACPMethod.sessionList, params: ListSessionsRequest(cwd: cwd, cursor: cursor), returning: ListSessionsResponse.self)
    }

    /// Removes a conversation from the agent's history for good. Only when the agent advertises
    /// `sessionCapabilities.delete`.
    public func deleteSession(id: String) async throws {
        do {
            _ = try await connection.request(ACPMethod.sessionDelete, params: DeleteSessionRequest(sessionId: id), returning: EmptyResult.self)
        } catch let error as ACPError where error.code == JSONRPCError.resourceNotFound {
            // Already gone, which is what deleting wanted.
        }
    }

    /// Ends the signed-in state. Only when the agent advertises `auth.logout`. What happens to
    /// sessions already open is up to the agent.
    public func logout() async throws {
        _ = try await connection.request(ACPMethod.logout, params: EmptyResult(), returning: EmptyResult.self)
    }

    /// Starts a turn. The turn ends with `.promptFinished` in `events`, after all its updates.
    @discardableResult
    public func prompt(sessionId: String, blocks: [ContentBlock], note: ACPNote? = nil) async throws -> JSONRPCID {
        try await connection.sendPrompt(PromptRequest(sessionId: sessionId, prompt: blocks), note: note)
    }

    /// Asks the agent to stop the running turn and answers its open requests, such as permission
    /// requests, as cancelled. The turn still ends through `.promptFinished`, normally with
    /// `.cancelled`.
    public func cancel(sessionId: String) async {
        await connection.cancel(sessionId: sessionId)
    }

    /// Like `cancel(sessionId:)`, but answers the open requests of every session in `sessions`,
    /// such as the session's own and those of its subagents.
    public func cancel(sessionId: String, answeringRequestsOf sessions: Set<String>) async {
        await connection.cancel(sessionId: sessionId, answeringRequestsOf: sessions)
    }

    /// Like `cancel(sessionId:)`, with a note for the record of what is sent; see `ACPNote`.
    public func cancel(sessionId: String, note: ACPNote?) async {
        await connection.cancel(sessionId: sessionId, answeringRequestsOf: [sessionId], note: note)
    }

    /// See `ACPConnection.withdrawPrompt(sessionId:)`.
    public func withdrawPrompt(sessionId: String) async -> Bool {
        await connection.withdrawPrompt(sessionId: sessionId)
    }

    /// See `ACPEvent.read`.
    public func handled(_ bytes: Int) { connection.handled(bytes) }

    /// Answers an open agent request as cancelled, whatever its kind: an elicitation with
    /// `cancel`. Returns false when it was
    /// already answered, withdrawn or the connection is gone.
    @discardableResult
    public func answerAsCancelled(_ id: JSONRPCID) async -> Bool {
        await connection.answerAsCancelled(id)
    }

    /// Switches the session's mode. Agents send no `current_mode_update` for it, so update local
    /// state once this returns.
    public func setMode(sessionId: String, modeId: String) async throws {
        _ = try await connection.request(ACPMethod.sessionSetMode, params: SetModeRequest(sessionId: sessionId, modeId: modeId), returning: EmptyResult.self)
    }

    /// Changes a config option and returns the full updated list.
    public func setConfigOption(sessionId: String, configId: String, value: JSONValue) async throws -> [SessionConfigOption] {
        let params = SetConfigOptionRequest(sessionId: sessionId, configId: configId, value: value)
        return try await connection.request(ACPMethod.sessionSetConfigOption, params: params, returning: SetConfigOptionResponse.self).configOptions
    }

    /// Answers a permission request from `events`. Returns false when it was already answered,
    /// withdrawn or the connection is gone.
    @discardableResult
    public func respond(toPermission id: JSONRPCID, with outcome: RequestPermissionOutcome) async -> Bool {
        await connection.respond(toPermission: id, with: outcome)
    }

    /// Answers an elicitation from `events`. Returns false when it was already answered,
    /// withdrawn or the connection is gone.
    @discardableResult
    public func respond(toElicitation id: JSONRPCID, with response: ElicitationResponse) async -> Bool {
        await connection.respond(toElicitation: id, with: response)
    }

    /// Closes the connection and stops the agent. With a `StdioTransport` this closes the agent's
    /// input and escalates to signals if it does not exit on its own.
    public func shutdown() async {
        await connection.close()
    }
}
