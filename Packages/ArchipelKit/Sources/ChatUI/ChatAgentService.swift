import ACPKit
import Foundation
import RemoteFolderKit

/// Why a `ChatAgentService` call did not get its answer.
public enum ChatAgentServiceError: Error, Sendable, Equatable, LocalizedError {
    /// The agent does not offer what was asked, such as `session/list`.
    case unsupported
    /// The service may not install the adapter, and none is installed yet.
    case notInstalled
    /// The agent wants a sign-in first. The failure carries its methods, split by who runs them.
    case signInRequired(ChatFailure)
    /// The agent could not be prepared, started or initialized.
    case couldNotStart(ChatFailure)
    /// The calling task was cancelled.
    case cancelled
    /// The agent refused, did not answer in time or quit; the text is for the user.
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupported: String(localized: "The agent doesn't offer this.")
        case .notInstalled: String(localized: "The agent's chat adapter isn't installed yet.")
        case let .signInRequired(failure), let .couldNotStart(failure): failure.message
        case .cancelled: String(localized: "Canceled.")
        case let .failed(message): message
        }
    }
}

/// Talks to an agent without a chat: lists or deletes its conversations, or signs it out, for
/// when no chat of that agent is open to ask.
///
/// Each call starts the agent, initializes it advertising no optional features, sends its
/// requests and stops the agent again, also when it fails or the calling task is cancelled. It
/// never opens a session, so it leaves nothing behind in the agent's history. Every wait on the
/// agent is bounded by the configuration's request time. Only `resolveLaunch`, `connect`,
/// `workingDirectory`, `agentName`, `clientInfo` and `timing` of the configuration are used.
/// `ChatOpener.service(for:launcher:)` builds one that never installs anything.
public struct ChatAgentService: Sendable {
    public let configuration: ChatSession.Configuration

    /// How long the agent gets to exit once its input is closed, before it is stopped.
    static let exitGrace: Duration = .seconds(2)

    public init(configuration: ChatSession.Configuration) {
        self.configuration = configuration
    }

    /// The agent's conversations, in `cwd` when given, as the agent orders them. Follows
    /// `nextCursor` for up to `pageLimit` pages within one process, since a cursor is not
    /// promised to mean anything to the next one.
    ///
    /// `cwd` is a folder as the app knows it, and has to be on the machine the agent runs on.
    public func sessions(in cwd: String?, pageLimit: Int = 10) async throws(ChatAgentServiceError) -> [SessionInfo] {
        try await listing(in: cwd, pageLimit: pageLimit).sessions
    }

    /// The same, with whether the limit left some out.
    public func listing(in cwd: String?, pageLimit: Int) async throws(ChatAgentServiceError) -> (sessions: [SessionInfo], isCut: Bool) {
        let timing = configuration.timing
        let folder = cwd.map(ChatFolder.init)
        if let folder, !configuration.folder.isOnSameMachine(as: folder) { throw .failed(RemoteFolderError().localizedDescription) }
        return try await withAgent(requiring: { $0.sessionCapabilities.list }) { client in
            var sessions: [SessionInfo] = []
            var seen: Set<String> = []
            var cursor: String?
            for _ in 0..<max(1, pageLimit) {
                let requested = cursor
                let page = try await Self.step(timing.request) { try await client.listSessions(cwd: folder?.agentPath, cursor: requested) }
                for session in page.sessions where seen.insert(session.sessionId).inserted {
                    sessions.append(session)
                }
                // A cursor that comes back unchanged would ask for the same page forever.
                guard let next = page.nextCursor, next != requested else { return (sessions, false) }
                cursor = next
            }
            return (sessions, true)
        }
    }

    /// Deletes a conversation from the agent's history. One the agent no longer knows counts as
    /// deleted. Do not pass a conversation open in a chat.
    public func delete(_ sessionID: String) async throws(ChatAgentServiceError) {
        let timing = configuration.timing
        try await withAgent(requiring: { $0.sessionCapabilities.delete }) { client in
            try await Self.step(timing.request) { try await client.deleteSession(id: sessionID) }
        }
    }

    /// Signs the agent out. Chats of the agent that are open learn of it when the agent next
    /// refuses them.
    public func signOut() async throws(ChatAgentServiceError) {
        let timing = configuration.timing
        try await withAgent(requiring: { $0.auth.logout }) { client in
            try await Self.step(timing.request) { try await client.logout() }
        }
    }

    // MARK: Running the agent

    /// A step that did not finish.
    private enum Interrupted: Error {
        case timedOut
        case cancelled
    }

    /// Starts the agent, initializes it, runs `body` if the agent offers what `requiring` asks
    /// for, and stops the agent whatever happened.
    private func withAgent<Value: Sendable>(
        requiring offers: @escaping @Sendable (AgentCapabilities) -> Bool,
        _ body: @escaping @Sendable (ACPClient) async throws -> Value
    ) async throws(ChatAgentServiceError) -> Value {
        let agentName = configuration.agentName
        guard !Task.isCancelled else { throw .cancelled }
        let launch: ChatLaunch
        do {
            launch = try await configuration.resolveLaunch { _ in }
        } catch ChatLaunchError.adapterNotInstalled {
            throw .notInstalled
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .couldNotStart(ChatSession.launchFailure(error, agentName: agentName))
        }
        guard !Task.isCancelled else { throw .cancelled }
        let connection: ChatAgentConnection
        do {
            connection = try await configuration.connect(launch, configuration.workingDirectory)
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .couldNotStart(.couldNotStart(agentName: agentName, message: error.localizedDescription))
        }
        let client = ACPClient(transport: connection.transport, limits: configuration.folder.isRemote ? .remote : .local)
        // Only answers count here, but what isn't read holds up the ones behind it.
        Task {
            for await event in client.events { if case let .read(bytes) = event { client.handled(bytes) } }
        }
        let result = await talk(to: client, connection: connection, requiring: offers, body)
        await connection.stop(client, exitWithin: Self.exitGrace)
        return try result.get()
    }

    private func talk<Value: Sendable>(
        to client: ACPClient,
        connection: ChatAgentConnection,
        requiring offers: @Sendable (AgentCapabilities) -> Bool,
        _ body: @Sendable (ACPClient) async throws -> Value
    ) async -> Result<Value, ChatAgentServiceError> {
        let agentName = configuration.agentName
        let clientInfo = configuration.clientInfo
        let response: InitializeResponse
        do {
            // No features: nothing here would show what they bring.
            response = try await Self.step(configuration.timing.request) { try await client.initialize(clientInfo: clientInfo) }
        } catch Interrupted.cancelled {
            return .failure(.cancelled)
        } catch Interrupted.timedOut {
            await connection.readStderr?()
            return .failure(.couldNotStart(.couldNotStart(agentName: agentName, message: String(localized: "\(agentName) didn't respond."), details: connection.stderrTail())))
        } catch ACPError.unsupportedProtocolVersion(let version) {
            return .failure(.couldNotStart(.unsupportedProtocolVersion(version, agentName: agentName)))
        } catch let error as ACPError where error.isAuthenticationRequired {
            return .failure(.signInRequired(ChatFailure.signInRequired(agentName: agentName, methods: [])))
        } catch {
            await connection.readStderr?()
            return .failure(.couldNotStart(.couldNotStart(
                agentName: agentName, message: Self.failureMessage(error, agentName: agentName), details: connection.stderrTail()
            )))
        }
        guard offers(response.agentCapabilities) else { return .failure(.unsupported) }
        do {
            return .success(try await body(client))
        } catch Interrupted.cancelled {
            return .failure(.cancelled)
        } catch Interrupted.timedOut {
            return .failure(.failed(String(localized: "\(agentName) didn't respond.")))
        } catch let error as ACPError where error.isAuthenticationRequired {
            return .failure(.signInRequired(ChatFailure.signInRequired(agentName: agentName, methods: response.authMethods)))
        } catch {
            return .failure(.failed(Self.failureMessage(error, agentName: agentName)))
        }
    }

    /// Runs one request, bounded by `limit` and given up on when the calling task is cancelled.
    private static func step<Value: Sendable>(_ limit: Duration, _ request: @escaping @Sendable () async throws -> Value) async throws -> Value {
        switch await runBounded(limit, request) {
        case let .finished(result): return try result.get()
        case .timedOut: throw Interrupted.timedOut
        case .cancelled: throw Interrupted.cancelled
        }
    }

    private static func failureMessage(_ error: any Error, agentName: String) -> String {
        if case .connectionClosed = error as? ACPError { return String(localized: "\(agentName) quit unexpectedly.") }
        return ChatSession.readableMessage(error)
    }
}
