import Foundation

public enum ACPError: Error, Sendable, Hashable, CustomStringConvertible, LocalizedError {
    case rpc(JSONRPCError)
    case unsupportedProtocolVersion(Int)
    /// The connection ended before the agent answered.
    case connectionClosed(ACPCloseReason)
    case invalidResponse(String)
    case encodingFailed(String)

    /// The agent wants the user to sign in first (`-32000`).
    public var isAuthenticationRequired: Bool {
        if case let .rpc(error) = self { error.isAuthenticationRequired } else { false }
    }

    /// The JSON-RPC error code, when the agent sent one.
    public var code: Int? {
        if case let .rpc(error) = self { error.code } else { nil }
    }

    /// The request ended as cancelled (`-32800`), normally because the task waiting for it was.
    public var isCancelled: Bool {
        if case let .rpc(error) = self { error.isCancelled } else { false }
    }

    public var description: String {
        switch self {
        case let .rpc(error): error.description
        case let .unsupportedProtocolVersion(version): String(localized: "The agent speaks ACP version \(version), which this app doesn't support")
        case let .connectionClosed(reason): reason.description
        case let .invalidResponse(message): String(localized: "Unexpected answer from the agent: \(message)")
        case let .encodingFailed(message): String(localized: "Couldn't encode a message: \(message)")
        }
    }

    public var errorDescription: String? { description }
}

/// Everything that arrives from the agent, in the order it arrived.
///
/// One stream on purpose: a turn's result must never overtake the updates sent before it, so
/// replies the consumer has to order against updates come through here too.
public enum ACPEvent: Sendable, Hashable {
    case sessionUpdate(SessionNotification)
    /// The agent asks the user to allow a tool call. Answer through `respond(toPermission:with:)`.
    case permissionRequest(id: JSONRPCID, RequestPermissionRequest)
    /// The agent withdrew a permission request it sent earlier (Codex does after `session/cancel`).
    /// The connection already answered it as cancelled; the UI should drop the prompt.
    case permissionRequestWithdrawn(id: JSONRPCID)
    /// The agent asks the user for input, through a form or a page to open. Only for a mode the
    /// client advertised. Answer through `respond(toElicitation:with:)`.
    case elicitationRequest(id: JSONRPCID, CreateElicitationRequest)
    /// The agent withdrew an elicitation, or the request it was tied to ended. The connection
    /// already answered it with `cancel`; the UI should drop it.
    case elicitationWithdrawn(id: JSONRPCID)
    /// The out-of-band part of a URL elicitation is done. The id may be one the client never
    /// saw or already finished with; ignore those.
    case elicitationCompleted(elicitationId: String)
    /// The reply to `session/prompt`: the turn is over, and every update of it came before this.
    /// A JSON-RPC error, such as `-32000` from Claude when signed out, arrives as a failure here.
    case promptFinished(sessionId: String, result: Result<PromptResponse, ACPError>)
    /// `session/load` was sent. Every update until `.sessionLoaded` is history being replayed;
    /// the replay itself carries no marker.
    case replayStarted(sessionId: String)
    /// The reply to `session/load`: the history replay is over.
    case sessionLoaded(sessionId: String, result: Result<SessionSetup, ACPError>)
    /// The agent's sign-in state from its `auth/status_update` notification, such as
    /// "authenticated" or "unauthenticated". Only the state is kept: the rest names the account.
    case authStatus(state: String)
    /// Something this side did, or an answer it got, in a recording. The caller knows these at the
    /// time, so they only come before `.pastEnded`, and after it for a request from the recording
    /// that is answered now.
    case recorded(ACPRecordedAction)
    /// The end of the recording an `ACPClient(continuing:)` started with.
    case pastEnded(ACPPastEnd)
    /// The transport took the prompt all the way to where its agent runs. Only for one that can tell;
    /// see `ACPTransport.delivered()`.
    case promptDelivered(sessionId: String)
    /// So many bytes were read up to here. Only with `ACPLimits.unhandled`, and then whoever reads the
    /// events has to pass it on to `ACPClient.handled(_:)`, or the agent is not listened to any more.
    case read(bytes: Int)
    /// Everything the agent had said by the time of `attach(_:backlog:)` came before this.
    case caughtUp
    /// Always the last event. Every outstanding request has failed by then.
    case closed(ACPCloseReason)
}

/// See `ACPEvent.recorded`.
public enum ACPRecordedAction: Sendable, Hashable {
    case initialized(InitializeResponse)
    /// `session/new` or `session/resume` was answered. A `session/load` has its own events.
    case sessionOpened(sessionId: String, SessionSetup, isNew: Bool)
    case promptSent(PromptRequest, note: Data?)
    case cancelSent(sessionId: String)
    /// Only for a request that was still open.
    case permissionAnswered(id: JSONRPCID, RequestPermissionOutcome)
    case elicitationAnswered(id: JSONRPCID, ElicitationResponse)
    case modeSet(sessionId: String, modeId: String)
    /// `options` is the agent's new list, empty from one that doesn't send it.
    case configOptionSet(sessionId: String, configId: String, value: JSONValue, options: [SessionConfigOption])
    case loggedOut
    /// See `ACPJournal.setNote(_:for:)`. Nil when it was taken back.
    case note(key: String, Data?)
    /// A line that was sent settled this note.
    case noteCleared(key: String)
}

/// Where a recording left the connection.
public struct ACPPastEnd: Sendable, Hashable {
    /// The methods of our requests the agent still owes an answer to. Those answers come as events
    /// where there is one for them, since whoever waited for them is gone.
    public var unanswered: [String]
    /// False when old messages are missing from the recording.
    public var isComplete: Bool

    public init(unanswered: [String], isComplete: Bool) {
        self.unanswered = unanswered
        self.isComplete = isComplete
    }
}

/// What a request from the agent asks of the client, which decides how it is answered when
/// nobody chooses: on `session/cancel`, when the agent withdraws it, or for an unknown session.
public enum AgentRequestKind: Sendable, Hashable {
    /// `session/request_permission`.
    case permission
    /// `elicitation/create`.
    case elicitation
}

/// A request from the agent the client has not answered yet.
public struct OpenAgentRequest: Sendable, Hashable {
    public let id: JSONRPCID
    public let kind: AgentRequestKind
    /// The session it belongs to; nil for a request outside any session.
    public let sessionId: String?
}

/// A JSON-RPC connection to an agent, with the ACP specifics of which replies need ordering.
///
/// Requests from the agent the client does not handle are answered with `-32601`, unknown
/// notifications and lines that are not JSON are ignored, so one bad message never ends the
/// connection. Reading starts on creation and stops when the transport ends or `close()` is called;
/// until then the connection keeps itself alive, so always close it.
public actor ACPConnection {
    public nonisolated let events: AsyncStream<ACPEvent>

    /// Nil only before `attach(_:backlog:)`, for a connection that continues a recording.
    private var transport: (any ACPTransport)?
    private let eventSink: AsyncStream<ACPEvent>.Continuation
    /// Every outgoing line goes through here, so lines are written in exactly the order the actor
    /// produced them. Awaiting the transport directly would let reentrant calls overtake each other.
    private let outbox: AsyncStream<Outgoing>.Continuation
    private let outgoing: AsyncStream<Outgoing>
    private var nextID = 0
    private var pending: [JSONRPCID: Pending] = [:]
    /// Our requests given up on after `$/cancel_request` went unanswered. An answer that still
    /// comes for one is expected and dropped.
    private var abandoned: Set<JSONRPCID> = []
    private let cancellationGrace: Duration
    /// Requests from the agent still waiting for our answer, so cancelling a session or the agent
    /// withdrawing one can answer them.
    private var agentRequests: [JSONRPCID: AgentRequest] = [:]
    private var agentRequestSequence = 0
    /// The elicitation modes `initialize` advertised. A request for any other is refused.
    private var elicitationModes: (form: Bool, url: Bool) = (false, false)
    private var endReason: ACPCloseReason?
    private var framer: JSONRPCLineFramer
    private let limits: ACPLimits
    private nonisolated let pace: ReadingPace?

    // Continuing a recording.
    private var past: ACPRecording?
    /// While the recording is gone through nothing is sent: what this side answered then is in it.
    private var isReliving = false
    /// Answers the recording has not shown to be sent, in order.
    private var owedAnswers: [(id: JSONRPCID, line: Data)] = []
    /// What was sent before `attach(_:backlog:)`, nil once it is on its way.
    private var unsent: [Outgoing]?
    /// How much more there is to read until everything from before the attach is, nil after that.
    private var backlog: Int?

    /// Lines queued and lines handed to the transport, so `close()` can let the queue drain.
    private var queuedLines = 0
    private var writtenLines = 0
    private var flushWaiters: [Int: (target: Int, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var nextFlushWaiter = 0

    private enum OrderedReply {
        case prompt(sessionId: String)
        case loadSession(sessionId: String)
        /// From a recording. Nobody waits for the answer, so its effect comes as an event.
        case recorded(@Sendable (Data) -> ACPRecordedAction?)
    }

    private struct Outgoing {
        var line: Data
        var note: ACPNote?
        /// Set for a prompt.
        var prompt: JSONRPCID?
    }

    private struct Pending {
        let sequence: Int
        var method = ""
        var continuation: CheckedContinuation<Data, any Error>?
        var ordered: OrderedReply?
        /// Runs once `$/cancel_request` was sent, and gives up on the answer when it ends.
        var cancellationTimer: Task<Void, Never>?
    }

    private struct AgentRequest {
        let kind: AgentRequestKind
        let sessionId: String?
        let sequence: Int
        /// One of our requests this one is tied to, which ends it when it ends.
        var scopeRequest: JSONRPCID?
    }

    /// `cancellationGrace` is how long a request whose task was cancelled waits for the agent to
    /// answer the `$/cancel_request` before it fails with `-32800` on its own.
    public init(transport: any ACPTransport, limits: ACPLimits = .local, cancellationGrace: Duration = .seconds(2)) {
        self.transport = transport
        framer = JSONRPCLineFramer(maximumLineLength: limits.message)
        self.limits = limits
        pace = limits.unhandled.map(ReadingPace.init)
        self.cancellationGrace = cancellationGrace
        (events, eventSink) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        (outgoing, outbox) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        Task { await self.readLoop(transport) }
        Task { await self.writeLoop(transport) }
    }

    /// Takes up a conversation where `recording` ends, with the agent process it was made with.
    ///
    /// Everything recorded comes through `events` first, up to `.pastEnded`, and nothing is sent
    /// for it a second time. Then the connection is as it was, open requests included, and can be
    /// used. What is sent waits until `attach(_:backlog:)` brings the pipe.
    public init(continuing recording: ACPRecording, limits: ACPLimits = .local, cancellationGrace: Duration = .seconds(2)) {
        past = recording
        unsent = []
        framer = JSONRPCLineFramer(maximumLineLength: limits.message)
        self.limits = limits
        pace = limits.unhandled.map(ReadingPace.init)
        self.cancellationGrace = cancellationGrace
        (events, eventSink) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        (outgoing, outbox) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        Task { await self.relive() }
    }

    /// `transport` has to go on at the exact byte where the recording ended, in both directions.
    /// `backlog` is how much the agent has said since, for `.caughtUp`. After `close()` this
    /// closes the transport.
    public func attach(_ transport: any ACPTransport, backlog: Int = 0) async {
        await relive()
        guard endReason == nil, self.transport == nil else { return await transport.close() }
        self.transport = transport
        self.backlog = backlog
        noteRead(0)
        unsent?.forEach { outbox.yield($0) }
        unsent = nil
        Task { await self.readLoop(transport) }
        Task { await self.writeLoop(transport) }
        // One from the recording may not have got there yet.
        for (id, entry) in pending {
            if case .prompt = entry.ordered { followDelivery(of: id, by: transport) }
        }
    }

    /// Why the connection ended, or nil while it is open.
    public var closeReason: ACPCloseReason? { endReason }

    /// Every request from the agent still waiting for an answer, oldest first.
    public var openAgentRequests: [OpenAgentRequest] {
        agentRequests
            .sorted { $0.value.sequence < $1.value.sequence }
            .map { OpenAgentRequest(id: $0.key, kind: $0.value.kind, sessionId: $0.value.sessionId) }
    }

    /// Oldest first.
    public var openPermissionRequests: [JSONRPCID] {
        openAgentRequests.filter { $0.kind == .permission }.map(\.id)
    }

    /// Which elicitation modes to accept from now on. `ACPClient.initialize` sets it from the
    /// features it advertises, before the agent can send any.
    func acceptElicitations(form: Bool, url: Bool) {
        elicitationModes = (form, url)
    }

    // MARK: Sending

    /// Sends a request and waits for its result.
    public func request<Result: Decodable & Sendable>(
        _ method: String,
        params: some Encodable & Sendable,
        returning: Result.Type = Result.self
    ) async throws -> Result {
        let data = try await sendAndWait(method, params: params, ordered: nil)
        return try Self.decodeResult(Result.self, from: data).get()
    }

    /// Sends `session/prompt` without waiting. The reply arrives as `.promptFinished` in `events`,
    /// after every update the agent sent before it. `note` goes into the transport's record, if it
    /// keeps one, and comes back in `ACPRecordedAction.promptSent`.
    @discardableResult
    public func sendPrompt(_ params: PromptRequest, note: ACPNote? = nil) throws -> JSONRPCID {
        try ensureOpen()
        let (id, line) = try makeRequest(ACPMethod.sessionPrompt, params: params)
        pending[id] = Pending(sequence: nextID, method: ACPMethod.sessionPrompt, continuation: nil, ordered: .prompt(sessionId: params.sessionId))
        enqueue(line, note: note, prompt: id)
        return id
    }

    /// Takes a prompt back that waits for `attach(_:backlog:)`. False when there is none: it may be on
    /// its way by now, and has to be cancelled then.
    public func withdrawPrompt(sessionId: String) -> Bool {
        guard endReason == nil, let index = unsent?.firstIndex(where: { line in
            guard let id = line.prompt, case let .prompt(session)? = pending[id]?.ordered else { return false }
            return session == sessionId
        }), let id = unsent?.remove(at: index).prompt else { return false }
        pending[id] = nil
        queuedLines -= 1
        return true
    }

    /// Sends `session/load` and waits for it. `events` brackets the replayed history with
    /// `.replayStarted` and `.sessionLoaded`, which is what a consumer that needs to tell replayed
    /// updates from live ones should go by: this method can return before the consumer has read
    /// the last replayed update.
    public func loadSession(_ params: ExistingSessionRequest) async throws -> SessionSetup {
        let data = try await sendAndWait(ACPMethod.sessionLoad, params: params, ordered: .loadSession(sessionId: params.sessionId))
        return try Self.decodeResult(SessionSetup.self, from: data).get()
    }

    public func notify(_ method: String, params: some Encodable & Sendable, note: ACPNote? = nil) throws {
        try ensureOpen()
        enqueue(try encode { try JSONRPCEncoding.notification(method: method, params: params) }, note: note)
    }

    /// Answers a request the agent sent.
    public func respond(to id: JSONRPCID, result: some Encodable & Sendable) throws {
        try ensureOpen()
        enqueueAnswer(to: id, try encode { try JSONRPCEncoding.response(id: id, result: result) })
    }

    /// Answers a request the agent sent with an error.
    public func respond(to id: JSONRPCID, error: JSONRPCError) throws {
        try ensureOpen()
        enqueueAnswer(to: id, try encode { try JSONRPCEncoding.response(id: id, error: error) })
    }

    /// Answers a permission request. Returns false when it is no longer open, for instance because
    /// `cancel(sessionId:)` already answered it, in which case nothing is sent.
    @discardableResult
    public func respond(toPermission id: JSONRPCID, with outcome: RequestPermissionOutcome) -> Bool {
        guard takeAgentRequest(id, ofKind: .permission) != nil else { return false }
        try? respond(to: id, result: RequestPermissionResponse(outcome: outcome))
        return true
    }

    /// Answers an elicitation. Returns false when it is no longer open, for instance because the
    /// agent withdrew it or `cancel(sessionId:)` answered it, in which case nothing is sent.
    @discardableResult
    public func respond(toElicitation id: JSONRPCID, with response: ElicitationResponse) -> Bool {
        guard takeAgentRequest(id, ofKind: .elicitation) != nil else { return false }
        try? respond(to: id, result: response)
        return true
    }

    /// Answers an open agent request the way its kind is answered when nobody chose anything:
    /// a permission request with `cancelled`, an elicitation with `cancel`. Returns false when it
    /// is no longer open.
    @discardableResult
    public func answerAsCancelled(_ id: JSONRPCID) -> Bool {
        guard let request = takeAgentRequest(id) else { return false }
        sendCancelledAnswer(to: id, kind: request.kind)
        return true
    }

    /// Sends `session/cancel` and answers every open request of the session as cancelled, as the
    /// protocol requires. Updates keep arriving until the prompt finishes.
    public func cancel(sessionId: String) {
        cancel(sessionId: sessionId, answeringRequestsOf: [sessionId])
    }

    /// Sends `session/cancel` for `sessionId` and answers every open request of the sessions in
    /// `sessions` as cancelled, oldest first. Cancelling a parent leaves a subagent's requests
    /// open until the subagent reports it stopped: until then the user may still answer them.
    /// `note` is as for `sendPrompt`.
    public func cancel(sessionId: String, answeringRequestsOf sessions: Set<String>, note: ACPNote? = nil) {
        guard endReason == nil else { return }
        try? notify(ACPMethod.sessionCancel, params: SessionIdParams(sessionId: sessionId), note: note)
        let open = openAgentRequests.filter { $0.sessionId.map(sessions.contains) ?? false }
        for request in open {
            answerAsCancelled(request.id)
        }
    }

    /// Removes an open agent request, of `kind` when given, so it is answered exactly once.
    private func takeAgentRequest(_ id: JSONRPCID, ofKind kind: AgentRequestKind? = nil) -> AgentRequest? {
        guard endReason == nil, let request = agentRequests[id], kind == nil || request.kind == kind else { return nil }
        agentRequests[id] = nil
        return request
    }

    private func sendCancelledAnswer(to id: JSONRPCID, kind: AgentRequestKind) {
        switch kind {
        case .permission:
            try? respond(to: id, result: RequestPermissionResponse(outcome: .cancelled))
        case .elicitation:
            try? respond(to: id, result: ElicitationResponse.cancel)
        }
    }

    private static func withdrawnEvent(_ id: JSONRPCID, kind: AgentRequestKind) -> ACPEvent {
        switch kind {
        case .permission: .permissionRequestWithdrawn(id: id)
        case .elicitation: .elicitationWithdrawn(id: id)
        }
    }

    /// Ends the connection and closes the transport. Outstanding requests fail and `events`
    /// finishes with `.closed(.closedByClient)`.
    ///
    /// Lines already queued, such as a `session/cancel` sent just before, are written first, for
    /// up to a second: closing a process transport closes the agent's input, and anything
    /// written after that is lost.
    public func close() async {
        await flush(within: .seconds(1))
        await finish(.closedByClient)
    }

    private func enqueue(_ line: Data, note: ACPNote? = nil, prompt: JSONRPCID? = nil) {
        queuedLines += 1
        let next = Outgoing(line: line, note: note, prompt: prompt)
        if unsent == nil { outbox.yield(next) } else { unsent?.append(next) }
    }

    private func enqueueAnswer(to id: JSONRPCID, _ line: Data) {
        if isReliving { owedAnswers.append((id, line)) } else { enqueue(line) }
    }

    /// Returns once every line queued so far was handed to the transport, or after `limit`, so an
    /// agent that stopped reading cannot hold a close up.
    private func flush(within limit: Duration) async {
        let target = queuedLines
        guard endReason == nil, transport != nil, writtenLines < target else { return }
        let id = nextFlushWaiter
        nextFlushWaiter += 1
        let timer = Task {
            try? await Task.sleep(for: limit)
            self.resumeFlushWaiter(id)
        }
        await withCheckedContinuation { flushWaiters[id] = (target, $0) }
        timer.cancel()
    }

    private func resumeFlushWaiter(_ id: Int) {
        flushWaiters.removeValue(forKey: id)?.continuation.resume()
    }

    /// Cancelling the waiting task does not end the wait at once: the agent is asked to drop the
    /// request, and its answer, a result or `-32800`, is what the caller gets. Only when none comes
    /// within `cancellationGrace` does the request fail with `-32800` on its own. Either way the
    /// request ends through `complete`, so an ordered reply such as `session/load` still closes
    /// its bracket in `events`.
    private func sendAndWait(_ method: String, params: some Encodable & Sendable, ordered: OrderedReply?) async throws -> Data {
        try ensureOpen()
        let (id, line) = try makeRequest(method, params: params)
        return try await withTaskCancellationHandler {
            // No suspension between here and storing the continuation, and the handler below
            // reaches the actor only through a task of its own, so it always finds the entry.
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = Pending(sequence: nextID, method: method, continuation: continuation, ordered: ordered)
                // Yielded before the request is even queued, so it precedes every replayed update.
                if case let .loadSession(sessionId) = ordered {
                    eventSink.yield(.replayStarted(sessionId: sessionId))
                }
                enqueue(line)
            }
        } onCancel: {
            Task { await self.cancelRequest(id) }
        }
    }

    private struct CancelRequestParams: Codable, Sendable {
        let requestId: JSONRPCID
    }

    private func cancelRequest(_ id: JSONRPCID) {
        guard endReason == nil, var entry = pending[id], entry.cancellationTimer == nil else { return }
        try? notify("$/cancel_request", params: CancelRequestParams(requestId: id))
        let grace = cancellationGrace
        entry.cancellationTimer = Task { [weak self] in
            do {
                try await Task.sleep(for: grace)
            } catch {
                return
            }
            await self?.abandonRequest(id)
        }
        pending[id] = entry
    }

    private func abandonRequest(_ id: JSONRPCID) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        abandoned.insert(id)
        withdrawRequests(tiedTo: id)
        let error = JSONRPCError(code: JSONRPCError.requestCancelled, message: "The agent did not answer the cancelled request")
        complete(entry, with: .failure(.rpc(error)))
    }

    private func makeRequest(_ method: String, params: some Encodable) throws -> (JSONRPCID, Data) {
        let id = JSONRPCID.int(nextID)
        let line = try encode { try JSONRPCEncoding.request(id: id, method: method, params: params) }
        nextID += 1
        return (id, line)
    }

    private func encode(_ body: () throws -> Data) throws -> Data {
        do {
            return try body()
        } catch {
            throw ACPError.encodingFailed(String(describing: error))
        }
    }

    private func ensureOpen() throws {
        if let endReason { throw ACPError.connectionClosed(endReason) }
    }

    // MARK: Receiving

    private func readLoop(_ transport: any ACPTransport) async {
        for await chunk in transport.incoming {
            guard endReason == nil else { break }
            do {
                for line in try framer.append(chunk) {
                    receive(line)
                }
            } catch {
                await finish(.protocolError("A message exceeded \(error.limit) bytes"))
                return
            }
            noteRead(chunk.count)
            await waitForReader(chunk.count)
        }
        guard endReason == nil else { return }
        await finish(await transport.closeReason())
    }

    /// How many lines may wait for an agent that doesn't read them. It gets an answer to every request
    /// this side doesn't know, so what it sends could pile up here as well.
    private static let unwrittenLimit = 1000

    /// Asking the transport for more is what lets the agent go on.
    private func waitForReader(_ count: Int) async {
        guard let pace else { return }
        eventSink.yield(.read(bytes: count))
        await pace.add(count)
        while endReason == nil, queuedLines - writtenLines > Self.unwrittenLimit { await flush(within: .seconds(1)) }
    }

    /// See `ACPEvent.read`.
    public nonisolated func handled(_ bytes: Int) { pace?.take(bytes) }

    private func noteRead(_ count: Int) {
        guard let left = backlog else { return }
        backlog = left > count ? left - count : nil
        if backlog == nil { eventSink.yield(.caughtUp) }
    }

    private func writeLoop(_ transport: any ACPTransport) async {
        for await next in outgoing {
            do {
                try await transport.send(next.line, note: next.note)
                writtenLines += 1
                if let id = next.prompt { followDelivery(of: id, by: transport) }
                for (id, waiter) in flushWaiters where waiter.target <= writtenLines {
                    resumeFlushWaiter(id)
                }
            } catch {
                guard endReason == nil else { return }
                // The agent is usually on its way out when its input breaks; its exit status says
                // more than the write error does.
                let reason = await transport.closeReason()
                await finish(reason == .endOfStream ? .transportError(String(describing: error)) : reason)
                return
            }
        }
    }

    private func followDelivery(of id: JSONRPCID, by transport: any ACPTransport) {
        Task { [weak self] in
            if await transport.delivered() { await self?.wasDelivered(id) }
        }
    }

    private func wasDelivered(_ id: JSONRPCID) {
        guard endReason == nil, case let .prompt(sessionId)? = pending[id]?.ordered else { return }
        eventSink.yield(.promptDelivered(sessionId: sessionId))
    }

    private func receive(_ line: Data) {
        // Not JSON-RPC at all: some agents print stray output on stdout. Skipping it beats dying.
        guard let header = try? ACPCoding.decode(JSONRPCHeader.self, from: line) else { return }
        switch header.kind {
        case let .response(id, error):
            guard let id, let entry = pending.removeValue(forKey: id) else {
                if let id { abandoned.remove(id) }
                return
            }
            entry.cancellationTimer?.cancel()
            withdrawRequests(tiedTo: id)
            complete(entry, with: error.map { .failure(.rpc($0)) } ?? .success(line))
        case let .request(id, method):
            receiveRequest(id: id, method: method, line: line)
        case let .notification(method):
            receiveNotification(method: method, line: line)
        }
    }

    private func receiveRequest(id: JSONRPCID, method: String, line: Data) {
        // Cards with an answer to give, and nobody goes through more than these.
        if [ACPMethod.sessionRequestPermission, ACPMethod.elicitationCreate].contains(method),
           line.count > limits.request ?? .max || agentRequests.count >= limits.openRequests ?? .max {
            try? respond(to: id, error: JSONRPCError(code: JSONRPCError.invalidParams, message: "Too much to ask at once"))
            return
        }
        switch method {
        case ACPMethod.sessionRequestPermission:
            guard let params = (try? ACPCoding.decode(ParamsEnvelope<RequestPermissionRequest>.self, from: line))?.params else {
                try? respond(to: id, error: JSONRPCError(code: JSONRPCError.invalidParams, message: "Invalid params for \(method)"))
                return
            }
            openAgentRequest(id, kind: .permission, sessionId: params.sessionId)
            eventSink.yield(.permissionRequest(id: id, params))
        case ACPMethod.elicitationCreate:
            receiveElicitation(id: id, line: line)
        default:
            try? respond(to: id, error: JSONRPCError(code: JSONRPCError.methodNotFound, message: "Method not found: \(method)"))
        }
    }

    private func openAgentRequest(_ id: JSONRPCID, kind: AgentRequestKind, sessionId: String?, scopeRequest: JSONRPCID? = nil) {
        agentRequestSequence += 1
        agentRequests[id] = AgentRequest(kind: kind, sessionId: sessionId, sequence: agentRequestSequence, scopeRequest: scopeRequest)
    }

    private func receiveElicitation(id: JSONRPCID, line: Data) {
        let modes = elicitationModes
        // A client that advertised no mode does not do elicitation at all, the same as before it
        // knew the method. Claude's adapter only asks when a mode was advertised anyway.
        guard modes.form || modes.url else {
            try? respond(to: id, error: JSONRPCError(code: JSONRPCError.methodNotFound, message: "Method not found: \(ACPMethod.elicitationCreate)"))
            return
        }
        func refuse(_ message: String) {
            try? respond(to: id, error: JSONRPCError(code: JSONRPCError.invalidParams, message: message))
        }
        guard let request = try? CreateElicitationRequest(line: line) else {
            refuse("Invalid params for \(ACPMethod.elicitationCreate)")
            return
        }
        switch request.mode {
        case .form where !modes.form, .url where !modes.url:
            // The protocol's answer to a mode the client did not advertise.
            refuse("This client does not support this elicitation mode")
            return
        case let .unknown(mode):
            // It must not be shown as a mode this client knows, and nothing else could be shown.
            refuse("Unsupported elicitation mode: \(mode)")
            return
        case .form, .url:
            break
        }
        switch request.scope {
        case let .session(sessionId, _):
            openAgentRequest(id, kind: .elicitation, sessionId: sessionId)
        case let .request(requestId):
            // Tied to a request that is over, or never was ours: nobody is waiting on the answer.
            guard pending[requestId] != nil else {
                try? respond(to: id, result: ElicitationResponse.cancel)
                return
            }
            openAgentRequest(id, kind: .elicitation, sessionId: nil, scopeRequest: requestId)
        }
        eventSink.yield(.elicitationRequest(id: id, request))
    }

    /// Answers and withdraws what was asked for the sake of `requestId`, which has just ended:
    /// the agent answered it, so it no longer needs the user for it.
    private func withdrawRequests(tiedTo requestId: JSONRPCID) {
        let tied = agentRequests
            .filter { $0.value.scopeRequest == requestId }
            .sorted { $0.value.sequence < $1.value.sequence }
        for (id, request) in tied {
            agentRequests[id] = nil
            sendCancelledAnswer(to: id, kind: request.kind)
            eventSink.yield(Self.withdrawnEvent(id, kind: request.kind))
        }
    }

    private struct AuthStatusParams: Decodable {
        let state: String
    }

    // Agents send notifications outside the spec without the `_` prefix it asks for, so anything
    // unrecognized is ignored whatever its name. Payloads are never logged: some carry the
    // user's email address.
    private func receiveNotification(method: String, line: Data) {
        switch method {
        case ACPMethod.sessionUpdate:
            // A malformed update is dropped on its own; the rest of the turn is still worth showing.
            guard let params = (try? ACPCoding.decode(ParamsEnvelope<SessionNotification>.self, from: line))?.params else { return }
            guard let limit = limits.text else {
                eventSink.yield(.sessionUpdate(params))
                return
            }
            guard let update = (line.count > limit ? params.update.shortened(to: limit) : params.update)?.withShortLabels() else { return }
            eventSink.yield(.sessionUpdate(SessionNotification(sessionId: params.sessionId, update: update)))
        case "$/cancel_request":
            // The id is one of the agent's, so it can only name a request the agent sent us.
            // Ours live in `pending` and are never confused with it, even when both are 0.
            guard
                let params = (try? ACPCoding.decode(ParamsEnvelope<CancelRequestParams>.self, from: line))?.params,
                let request = takeAgentRequest(params.requestId)
            else { return }
            sendCancelledAnswer(to: params.requestId, kind: request.kind)
            eventSink.yield(Self.withdrawnEvent(params.requestId, kind: request.kind))
        case ACPMethod.elicitationComplete:
            guard let params = (try? ACPCoding.decode(ParamsEnvelope<CompleteElicitationNotification>.self, from: line))?.params else { return }
            eventSink.yield(.elicitationCompleted(elicitationId: params.elicitationId))
        case "auth/status_update", "_auth/status_update":
            guard let params = (try? ACPCoding.decode(ParamsEnvelope<AuthStatusParams>.self, from: line))?.params else { return }
            eventSink.yield(.authStatus(state: params.state))
        default:
            break
        }
    }

    private func complete(_ entry: Pending, with outcome: Swift.Result<Data, ACPError>) {
        switch entry.ordered {
        case let .prompt(sessionId):
            eventSink.yield(.promptFinished(sessionId: sessionId, result: outcome.flatMap { Self.decodeResult(PromptResponse.self, from: $0) }))
        case let .loadSession(sessionId):
            eventSink.yield(.sessionLoaded(sessionId: sessionId, result: outcome.flatMap { Self.decodeResult(SessionSetup.self, from: $0) }))
        case let .recorded(action):
            if case let .success(line) = outcome, let action = action(line) { eventSink.yield(.recorded(action)) }
        case nil:
            break
        }
        entry.continuation?.resume(with: outcome.mapError { $0 as any Error })
    }

    static func decodeResult<T: Decodable>(_ type: T.Type, from line: Data) -> Swift.Result<T, ACPError> {
        do {
            if let result = try ACPCoding.decode(ResultEnvelope<T>.self, from: line).result {
                return .success(result)
            }
            // `null` where `{}` was meant; types whose fields are all optional still make sense of it.
            return .success(try JSONValue.object([:]).decode(as: T.self))
        } catch {
            return .failure(.invalidResponse(String(describing: error)))
        }
    }

    // MARK: Closing

    private func finish(_ reason: ACPCloseReason) async {
        guard endReason == nil else { return }
        endReason = reason
        pace?.end()
        let error = ACPError.connectionClosed(reason)
        let failed = pending.values.sorted { $0.sequence < $1.sequence }
        pending = [:]
        abandoned = []
        agentRequests = [:]
        for entry in failed {
            entry.cancellationTimer?.cancel()
            complete(entry, with: .failure(error))
        }
        eventSink.yield(.closed(reason))
        eventSink.finish()
        outbox.finish()
        for id in flushWaiters.keys { resumeFlushWaiter(id) }
        await transport?.close()
    }
}

// MARK: - Going through a recording

extension ACPConnection {
    /// In one step, so whoever reads `events` finds the connection as the recording left it.
    private func relive() async {
        guard let recording = past, endReason == nil else { return }
        past = nil
        isReliving = true
        var isTooLong = false
        for entry in recording.entries {
            switch entry {
            case let .received(bytes), let .earlierReceived(bytes):
                do {
                    for line in try framer.append(bytes) { receive(line) }
                } catch {
                    isTooLong = true
                }
            case let .sent(bytes, note), let .earlierSent(bytes, note):
                reliveSent(bytes, note)
                if let key = note?.clears { eventSink.yield(.recorded(.noteCleared(key: key))) }
            case let .note(key, data):
                eventSink.yield(.recorded(.note(key: key, data)))
            }
        }
        isReliving = false
        let unanswered = pending.values.sorted { $0.sequence < $1.sequence }.map(\.method)
        eventSink.yield(.pastEnded(ACPPastEnd(unanswered: unanswered, isComplete: recording.isComplete)))
        // The app died between hearing the request and answering it, and the agent still waits.
        for answer in owedAnswers { enqueue(answer.line) }
        owedAnswers = []
        if isTooLong { await finish(.protocolError("A message exceeded \(framer.maximumLineLength) bytes")) }
    }

    private func reliveSent(_ line: Data, _ note: ACPNote?) {
        guard let header = try? ACPCoding.decode(JSONRPCHeader.self, from: line) else { return }
        switch header.kind {
        case let .request(id, method):
            if case let .int(number) = id { nextID = max(nextID, number + 1) }
            pending[id] = Pending(sequence: nextID, method: method, continuation: nil, ordered: reliveRequest(method, line, note))
        case .notification(ACPMethod.sessionCancel):
            guard let params: SessionIdParams = Self.params(of: line) else { return }
            eventSink.yield(.recorded(.cancelSent(sessionId: params.sessionId)))
        case .notification:
            break
        case let .response(id, _):
            guard let id else { return }
            owedAnswers.removeAll { $0.id == id }
            guard let request = takeAgentRequest(id) else { return }
            switch request.kind {
            case .permission:
                let answer = try? Self.decodeResult(RequestPermissionResponse.self, from: line).get()
                eventSink.yield(.recorded(.permissionAnswered(id: id, answer?.outcome ?? .cancelled)))
            case .elicitation:
                let answer = try? Self.decodeResult(ElicitationResponse.self, from: line).get()
                eventSink.yield(.recorded(.elicitationAnswered(id: id, answer ?? .cancel)))
            }
        }
    }

    /// Takes note of what a request means for the connection, and says what its answer will.
    private func reliveRequest(_ method: String, _ line: Data, _ note: ACPNote?) -> OrderedReply? {
        switch method {
        case ACPMethod.initialize:
            if let params: InitializeRequest = Self.params(of: line) {
                acceptElicitations(form: params.clientCapabilities.elicitation.form, url: params.clientCapabilities.elicitation.url)
            }
            return .recorded { answer in
                guard let response = try? Self.decodeResult(InitializeResponse.self, from: answer).get(),
                      response.protocolVersion == ACPClient.protocolVersion
                else { return nil }
                return .initialized(response)
            }
        case ACPMethod.sessionNew:
            return .recorded { answer in
                (try? Self.decodeResult(NewSessionResponse.self, from: answer).get()).map { .sessionOpened(sessionId: $0.sessionId, $0.setup, isNew: true) }
            }
        case ACPMethod.sessionResume:
            guard let params: SessionIdParams = Self.params(of: line) else { return nil }
            return .recorded { answer in
                (try? Self.decodeResult(SessionSetup.self, from: answer).get()).map { .sessionOpened(sessionId: params.sessionId, $0, isNew: false) }
            }
        case ACPMethod.sessionLoad:
            guard let params: SessionIdParams = Self.params(of: line) else { return nil }
            eventSink.yield(.replayStarted(sessionId: params.sessionId))
            return .loadSession(sessionId: params.sessionId)
        case ACPMethod.sessionPrompt:
            guard let params: PromptRequest = Self.params(of: line) else { return nil }
            eventSink.yield(.recorded(.promptSent(params, note: note?.data)))
            return .prompt(sessionId: params.sessionId)
        case ACPMethod.sessionSetMode:
            guard let params: SetModeRequest = Self.params(of: line) else { return nil }
            return .recorded { _ in .modeSet(sessionId: params.sessionId, modeId: params.modeId) }
        case ACPMethod.sessionSetConfigOption:
            guard let params: SetConfigOptionRequest = Self.params(of: line) else { return nil }
            return .recorded { answer in
                (try? Self.decodeResult(SetConfigOptionResponse.self, from: answer).get())
                    .map { .configOptionSet(sessionId: params.sessionId, configId: params.configId, value: params.value, options: $0.configOptions) }
            }
        case ACPMethod.logout:
            return .recorded { _ in .loggedOut }
        default:
            return nil
        }
    }

    private static func params<Params: Decodable>(of line: Data) -> Params? {
        (try? ACPCoding.decode(ParamsEnvelope<Params>.self, from: line))?.params
    }
}
