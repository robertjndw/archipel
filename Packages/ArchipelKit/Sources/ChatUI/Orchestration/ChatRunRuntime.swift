import AgentKit
import ACPKit
import ArchipelCore
import Foundation
import Observation

/// The agent sessions of one orchestrator run, as chats.
///
/// Each session the run asks for is a `ChatSession` of its own, which the run's tab shows with the
/// ordinary chat view. They live here and not among the worktree's sessions: a worker is part of
/// its run, not a tab, and a build that does not know runs would otherwise show each one as a chat
/// of its own and start it.
///
/// A chat tells its one owner about turns ending, and this is that owner. A turn the engine
/// started is handed back as the result of `runTurn`; one the user started by typing into the
/// chat is reported as an event, so the engine can tell its own prompts from the user's.
@MainActor @Observable
public final class ChatRunRuntime: RunRuntime {
    /// Builds the chat for an agent in a folder, restoring an earlier conversation when given its
    /// id. Nil when the agent has no chat or is not installed. Throws for any other reason.
    public typealias MakeChat = @MainActor (_ agent: AgentKind, _ folder: URL, _ resuming: String?) async throws -> ChatSession?

    /// The run's chats by session id. Ended ones stay, so a finished task's conversation can
    /// still be read for as long as the run is open.
    public internal(set) var chats: [UUID: ChatSession] = [:]

    @ObservationIgnored public let events: AsyncStream<RuntimeEvent>
    @ObservationIgnored private let continuation: AsyncStream<RuntimeEvent>.Continuation
    @ObservationIgnored private let makeChat: MakeChat
    @ObservationIgnored private let modes: AccessModes
    @ObservationIgnored private var agents: [UUID: AgentKind] = [:]
    /// The engine's turn in each session, waiting for its end.
    @ObservationIgnored private var engineTurns: [UUID: CheckedContinuation<TurnResult, Never>] = [:]
    /// Sessions in which the user's own prompt is running.
    @ObservationIgnored private var userTurns: Set<UUID> = []
    /// Engine prompts held back until the user's running turn in that session is over.
    @ObservationIgnored private var idleWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    /// Permission requests already passed on, to notice the ones the user answered in the chat.
    @ObservationIgnored private var reportedAsks: [UUID: Set<String>] = [:]
    /// Sessions whose agent may ask the user questions, and the question each was last reported
    /// to wait on.
    @ObservationIgnored private var takesQuestions: Set<UUID> = []
    @ObservationIgnored private var reportedQuestions: [UUID: String] = [:]
    @ObservationIgnored private var ended: Set<UUID> = []
    /// What each chat had cost so far when a turn of it last ended. Agents report a running total.
    @ObservationIgnored private var costs: [UUID: Double] = [:]

    public init(makeChat: @escaping MakeChat, modes: AccessModes = .builtIn) {
        self.makeChat = makeChat
        self.modes = modes
        (events, continuation) = AsyncStream.makeStream(of: RuntimeEvent.self, bufferingPolicy: .unbounded)
    }

    public func chat(for session: UUID) -> ChatSession? {
        chats[session]
    }

    /// Whether the agent process of `session` is still there to talk to.
    public func isOpen(_ session: UUID) -> Bool {
        chats[session] != nil && !ended.contains(session)
    }

    // MARK: RunRuntime

    public func startSession(_ request: AgentSessionRequest) async throws -> AgentSessionInfo {
        guard let chat = try await makeChat(request.agent, request.workingDirectory, request.resumeAgentSessionID) else {
            throw StartError(message: String(localized: "\(request.agent.rawValue) has no chat to run this in, or isn't installed."))
        }
        let id = request.sessionID
        // A run goes on with nobody watching, and a question nobody answers would hold it for
        // good. Not advertised, the agent never asks: it falls back as it does for any client
        // without them. Suggestions are for someone typing, which nobody is, and a run reads
        // its result from the turn, so subagents stay inside the agent as they are without them.
        //
        // The planner is the exception for questions: the user is part of that conversation, and
        // picking from options is quicker than answering a paragraph. While a question is open
        // the run shows that it waits for the user.
        var withheld: ClientFeatures = [.elicitationURL, .promptSuggestions, .subagents]
        if request.role == .planner {
            takesQuestions.insert(id)
        } else {
            takesQuestions.remove(id)
            withheld.insert(.elicitationForm)
        }
        reportedQuestions[id] = nil
        chat.withheldFeatures = withheld
        chat.onEvent = { [weak self, weak chat] event in
            guard let self, let chat, self.chats[id] === chat else { return }
            self.receive(event, from: chat, in: id)
        }
        // A session id can be asked for again, when a start is retried. The older chat is done.
        if let replaced = chats[id] { Task { await replaced.shutDown() } }
        chats[id] = chat
        agents[id] = request.agent
        ended.remove(id)
        if takesQuestions.contains(id) { watchQuestions(of: chat, in: id) }
        await chat.start()

        switch chat.phase {
        case .ready:
            break
        case .failed(let failure):
            await abandon(chat, in: id)
            if case .signInRequired = failure.reason { throw RunRuntimeError.signInRequired(failure.message) }
            if case .couldNotRestore(let error) = failure.reason {
                // The chat's own message goes with its buttons, which a run doesn't show.
                throw StartError(message: String(localized: "The conversation couldn't be restored. \(error)"))
            }
            throw StartError(message: failure.message)
        case .ended(let ending):
            await abandon(chat, in: id)
            throw StartError(message: ending.message)
        case .starting:
            await abandon(chat, in: id)
            throw StartError(message: String(localized: "\(chat.agentName) didn't finish starting."))
        }

        var notes: [String] = []
        let mode: String?
        do {
            mode = try await applyMode(for: request, to: chat, notes: &notes)
        } catch {
            await abandon(chat, in: id)
            throw error
        }
        let model = await applyModel(request.model, to: chat, notes: &notes)
        // A reopened conversation starts from what it cost before, which was counted then.
        costs[id] = chat.transcript.usage?.cost?.amount
        return AgentSessionInfo(
            agentSessionID: chat.isAgentSessionIDConfirmed ? chat.agentSessionID : nil,
            resolvedMode: mode,
            resolvedModel: model,
            notes: notes
        )
    }

    /// A start that failed leaves a chat that may still have its agent process, waiting at a
    /// sign-in for instance. Nothing else would ever end it: the run never got a session to end.
    private func abandon(_ chat: ChatSession, in id: UUID) async {
        ended.insert(id)
        await chat.shutDown()
    }

    public func runTurn(_ prompt: String, displayedAs line: String?, in session: UUID) async -> TurnResult {
        guard let chat = chats[session], !ended.contains(session) else { return TurnResult(outcome: .processExited) }
        // A chat takes one prompt at a time. While the user's own is running, the engine's waits
        // its turn instead of failing: the user answering in a chat must not cost a task an attempt.
        if userTurns.contains(session) {
            await withCheckedContinuation { idle in idleWaiters[session, default: []].append(idle) }
            guard !ended.contains(session) else { return TurnResult(outcome: .processExited) }
        }
        // One turn at a time per chat. The engine never sends two, so a second one means the first
        // was abandoned; ending it keeps its caller from waiting forever.
        engineTurns.removeValue(forKey: session)?.resume(returning: TurnResult(outcome: .cancelled))
        return await withCheckedContinuation { waiting in
            engineTurns[session] = waiting
            let sent = line.map { chat.send(text: prompt, displayedAs: $0) } ?? chat.send(text: prompt)
            // Sending may find that the agent has just ended, which already finished this turn.
            if !sent, let waiting = engineTurns.removeValue(forKey: session) {
                waiting.resume(returning: TurnResult(outcome: .failed(String(localized: "\(chat.agentName) couldn't take the prompt."))))
            }
        }
    }

    public func cancelTurn(in session: UUID) async {
        await chats[session]?.cancel()
    }

    public func endSession(_ session: UUID) async {
        guard let chat = chats[session], ended.insert(session).inserted else { return }
        // A chat that is shutting down reports nothing more, so whoever waits for its turn hears it here.
        engineTurns.removeValue(forKey: session)?.resume(returning: TurnResult(outcome: .cancelled))
        userTurns.remove(session)
        releaseIdleWaiters(of: session)
        reportedAsks[session] = nil
        reportedQuestions[session] = nil
        // The run is done with this conversation for good, so the agent may free it.
        await chat.shutDown(closingSession: true)
    }

    public func respond(to askID: String, in session: UUID, optionID: String) async {
        guard let chat = chats[session], let request = chat.permissionRequests.first(where: { Self.askID($0) == askID }) else { return }
        reportedAsks[session]?.remove(askID)
        await chat.respond(to: request, optionId: optionID)
    }

    /// Ends every session and waits for the agents to be gone, for when what they work on is
    /// about to be removed.
    public func endAll() async {
        for (id, chat) in chats {
            if ended.insert(id).inserted {
                engineTurns.removeValue(forKey: id)?.resume(returning: TurnResult(outcome: .cancelled))
                userTurns.remove(id)
                releaseIdleWaiters(of: id)
                reportedAsks[id] = nil
                reportedQuestions[id] = nil
            }
            // A chat already asked to end returns at once here; its agent was told to stop then.
            await chat.shutDown(exitWithin: .seconds(3))
        }
    }

    /// At app quit: stops every agent process at once, without waiting for any of them.
    public func terminateAll() {
        for (id, chat) in chats {
            if ended.insert(id).inserted {
                engineTurns.removeValue(forKey: id)?.resume(returning: TurnResult(outcome: .cancelled))
                releaseIdleWaiters(of: id)
            }
            // An ended session's agent may still be on its way out, and only a signal stops it now.
            chat.terminateNow()
        }
        continuation.finish()
    }

    // MARK: Chat events

    private func receive(_ event: ChatSession.Event, from chat: ChatSession, in id: UUID) {
        switch event {
        case .agent(.promptSubmitted):
            if engineTurns[id] == nil, userTurns.insert(id).inserted { continuation.yield(.userTurnStarted(sessionID: id)) }
        case .agent(.activity):
            continuation.yield(.activity(sessionID: id))
        case .agent(.attentionRequested):
            break
        case .agent(.turnFinished), .agent(.turnFailed), .agent(.turnInterrupted):
            var result = result(of: chat)
            (result.cost, result.currency) = costOfTurn(in: chat, id)
            finishTurn(result, in: id)
        case .agent(.processExited):
            ended.insert(id)
            finishTurn(TurnResult(outcome: .processExited, text: chat.transcript.lastAgentTextOfTurn ?? ""), in: id)
            releaseIdleWaiters(of: id)
            continuation.yield(.sessionEnded(sessionID: id))
        case .agent:
            break
        case .agentSessionIDConfirmed(let agentSessionID):
            continuation.yield(.agentSessionIDConfirmed(sessionID: id, id: agentSessionID))
        case .failed(let failure):
            // After the start, this is a turn the agent refused until the user signs in.
            let outcome: TurnOutcome = if case .signInRequired = failure.reason { .signInRequired } else { .failed(failure.message) }
            finishTurn(TurnResult(outcome: outcome), in: id)
        case .titleChanged, .usageChanged, .unsentTextTaken:
            break
        case .agentNotice:
            // The chat shows it to whoever looks. A turn's result is the agent's reply, and a
            // passing remark must not change it.
            break
        }
        syncPermissions(of: chat, in: id)
        syncQuestions(of: chat, in: id)
    }

    /// Tells the run which question a session waits on, and when it waits on none any more.
    ///
    /// In a session that may not ask, a question that arrives anyway, from an agent that asks
    /// without being told it may, is put away at once so the turn goes on.
    private func syncQuestions(of chat: ChatSession, in id: UUID) {
        let open = chat.elicitations
        guard takesQuestions.contains(id) else {
            guard !open.isEmpty else { return }
            Task {
                for elicitation in open { await chat.dismiss(elicitation) }
            }
            return
        }
        if let message = open.first?.message, !ended.contains(id) {
            guard reportedQuestions[id] != message else { return }
            reportedQuestions[id] = message
            continuation.yield(.questionAsked(sessionID: id, message: message))
        } else if reportedQuestions.removeValue(forKey: id) != nil {
            continuation.yield(.questionsSettled(sessionID: id))
        }
    }

    /// The chat sends no event when the user answers a question, and the agent may think for a
    /// while before the next one. Observing the questions tells the run right away that it no
    /// longer waits.
    private func watchQuestions(of chat: ChatSession, in id: UUID) {
        withObservationTracking {
            _ = chat.elicitations
        } onChange: { [weak self, weak chat] in
            // This runs before the change is applied, so the read is deferred.
            Task { @MainActor in
                guard let self, let chat, self.chats[id] === chat else { return }
                self.syncQuestions(of: chat, in: id)
                if !self.ended.contains(id) { self.watchQuestions(of: chat, in: id) }
            }
        }
    }

    private func finishTurn(_ result: TurnResult, in id: UUID) {
        if let waiting = engineTurns.removeValue(forKey: id) {
            userTurns.remove(id)
            waiting.resume(returning: result)
        } else if userTurns.remove(id) != nil {
            continuation.yield(.userTurnFinished(sessionID: id, result: result))
            releaseIdleWaiters(of: id)
        }
    }

    private func costOfTurn(in chat: ChatSession, _ id: UUID) -> (Double?, String?) {
        guard let cost = chat.transcript.usage?.cost else { return (nil, nil) }
        let before = costs[id] ?? 0
        costs[id] = cost.amount
        // Less than before is an agent that began counting again.
        return (cost.amount >= before ? cost.amount - before : cost.amount, cost.currency)
    }

    private func releaseIdleWaiters(of id: UUID) {
        for waiter in idleWaiters.removeValue(forKey: id) ?? [] { waiter.resume() }
    }

    private func result(of chat: ChatSession) -> TurnResult {
        // Only this turn's: the run has already judged earlier replies.
        let text = chat.transcript.lastAgentTextOfTurn ?? ""
        if let error = chat.turnError { return TurnResult(outcome: .failed(error), text: text) }
        let outcome: TurnOutcome = switch chat.transcript.lastStopReason {
        case .endTurn: .endTurn
        case .cancelled: .cancelled
        case .maxTokens: .maxTokens
        case .refusal: .refusal
        case .maxTurnRequests: .failed(String(localized: "\(chat.agentName) reached its limit of steps for one turn."))
        case .unknown(let reason): .failed(String(localized: "\(chat.agentName) stopped: \(reason)."))
        case nil: .failed(String(localized: "\(chat.agentName) ended the turn without saying why."))
        }
        return TurnResult(outcome: outcome, text: text)
    }

    /// Passes on requests not yet seen, and takes back the ones that are gone. The user can
    /// answer a request in the chat itself, and the chat says nothing special when they do.
    private func syncPermissions(of chat: ChatSession, in id: UUID) {
        let open = Dictionary(chat.permissionRequests.map { (Self.askID($0), $0) }) { first, _ in first }
        var reported = reportedAsks[id] ?? []
        for gone in reported.subtracting(open.keys) {
            reported.remove(gone)
            continuation.yield(.permissionWithdrawn(id: gone, sessionID: id))
        }
        for request in chat.permissionRequests {
            let askID = Self.askID(request)
            guard reported.insert(askID).inserted else { continue }
            continuation.yield(.permissionAsked(Self.ask(for: request, id: askID, in: id)))
        }
        reportedAsks[id] = reported.isEmpty ? nil : reported
    }

    static func askID(_ request: ChatPermissionRequest) -> String {
        request.id.description
    }

    static func ask(for request: ChatPermissionRequest, id: String, in session: UUID) -> PermissionAsk {
        // A place the agent named but the app could not read is a place nobody checked. Told as
        // a call of no known kind, it goes to the user whatever the rest of it looks like.
        let unreadable = request.toolCall.hasUnreadableLocations || request.requestedToolCall.hasUnreadableLocations
        let kind: PermissionToolKind = if unreadable { .other } else { switch request.toolCall.kind {
        case .read: .read
        case .edit: .edit
        case .delete: .delete
        case .move: .move
        case .search: .search
        case .execute: .execute
        case .think: .think
        case .fetch: .fetch
        case .switchMode: .switchMode
        case .other: .other
        } }
        let options = request.options.map { option in
            let kind: ArchipelCore.PermissionOptionKind = switch option.kind {
            case .allowOnce: .allowOnce
            case .allowAlways: .allowAlways
            case .rejectOnce: .rejectOnce
            case .rejectAlways: .rejectAlways
            case .unknown: .other
            }
            return PermissionAskOption(id: option.optionId, kind: kind, name: option.name)
        }
        return PermissionAsk(
            id: id,
            sessionID: session,
            toolKind: kind,
            title: request.toolCall.title,
            paths: request.toolCall.locations.map(\.path),
            options: options
        )
    }

    // MARK: Mode and model

    /// Puts the session in the first mode the agent offers among those that fit the request's
    /// access. The agent's answer is what counts, so the mode it ends up in is read back.
    ///
    /// A role that must not change anything, and every role when the user asked to be asked about
    /// everything, only starts once such a mode is confirmed. Starting it in whatever mode the
    /// agent happens to be in could hand a reviewer the right to edit, or skip the questions the
    /// user asked for. A worker that edits anyway is let through with a note.
    private func applyMode(for request: AgentSessionRequest, to chat: ChatSession, notes: inout [String]) async throws -> String? {
        // Asking about everything is a matter for the roles that change things. A planner or a
        // reviewer under that setting still belongs in its read-only mode.
        let access: AccessLevel = request.access == .ask && request.role != .worker ? .readOnly : request.access
        let mustConfirm = access != .edit
        func refuse(_ reason: String) -> StartError {
            let need = request.access == .ask ? String(localized: "asks before each change") : String(localized: "can't change files")
            return StartError(message: String(localized: "\(chat.agentName) \(reason), so this role can't be sure it is in a mode that \(need)."))
        }
        guard let control = chat.controls.first(where: { $0.category == .mode }) else {
            if mustConfirm { throw refuse(String(localized: "doesn't let Archipel choose its mode")) }
            notes.append(String(localized: "\(chat.agentName) doesn't let Archipel choose its mode, so it runs in its own."))
            return nil
        }
        let offered = control.choices.map(\.value)
        // Read from what really started: a launch is bounded at the moment it is resolved.
        let bounded = chat.resolvedLaunch?.isBounded == true
        guard let mode = modes.candidates(for: request.agent, access: access, bounded: bounded).first(where: offered.contains) else {
            if mustConfirm { throw refuse(String(localized: "offers no mode Archipel knows for this")) }
            notes.append(String(localized: "\(chat.agentName) offers no mode Archipel knows for this role, so it runs in its own: \(control.currentChoiceName ?? String(localized: "default"))."))
            return control.currentValue
        }
        if control.currentValue != mode, await !chat.setControl(control.id, to: mode) {
            if mustConfirm { throw refuse(String(localized: "wouldn't switch modes")) }
            notes.append(String(localized: "\(chat.agentName) wouldn't switch to the mode this role needs."))
        }
        return chat.controls.first { $0.id == control.id }?.currentValue
    }

    private func applyModel(_ preference: ModelPreference?, to chat: ChatSession, notes: inout [String]) async -> String? {
        if let wanted = preference?.model, let control = chat.controls.first(where: { $0.category == .model }) {
            if let value = Self.match(wanted, among: control.choices) {
                if control.currentValue != value { await chat.setControl(control.id, to: value) }
            } else {
                notes.append(String(localized: "\(chat.agentName) doesn't offer the model \"\(wanted)\", so it uses \(control.currentChoiceName ?? String(localized: "its default"))."))
            }
        }
        if let wanted = preference?.thoughtLevel, let control = chat.controls.first(where: { $0.category == .thoughtLevel }),
           let value = Self.match(wanted, among: control.choices), control.currentValue != value
        {
            // No note when the level is missing: it is a refinement, and agents name theirs freely.
            await chat.setControl(control.id, to: value)
        }
        return chat.controls.first { $0.category == .model }?.currentChoiceName
    }

    static func match(_ wanted: String, among choices: [ConfigOptionValue]) -> String? {
        AgentModelCatalog.match(wanted, among: choices)
    }

    public struct StartError: LocalizedError {
        var message: String
        public var errorDescription: String? { message }

        public init(message: String) { self.message = message }
    }
}

extension ChatControl {
    /// Every choice of a select, whatever group it is in.
    var choices: [ConfigOptionValue] {
        guard case let .select(_, groups) = value else { return [] }
        return groups.flatMap(\.choices)
    }
}

/// Which of an agent's modes fits each level of access a run gives a role. Mode ids are the
/// agent's own, so this is a table per agent, tried in order against what the agent offers.
public struct AccessModes: Sendable {
    private var table: [String: [AccessLevel: [String]]]
    /// What fits inside the app's sandbox, for the agents where that differs from `table`.
    private var boundedTable: [String: [AccessLevel: [String]]]

    public init(_ table: [String: [AccessLevel: [String]]], bounded boundedTable: [String: [AccessLevel: [String]]] = [:]) {
        self.table = table
        self.boundedTable = boundedTable
    }

    /// `bounded` for a session whose agent runs inside the app's sandbox.
    public func candidates(for agent: AgentKind, access: AccessLevel, bounded: Bool = false) -> [String] {
        let modes = bounded ? boundedTable[agent.rawValue] ?? table[agent.rawValue] : table[agent.rawValue]
        return modes?[access] ?? []
    }

    /// What each agent's `ACPSupport.accessModes` declares. An agent without chat support has no
    /// entry.
    ///
    /// No entry names a mode whose point is to skip the agent's own checks, such as Codex's full
    /// access: a run works unattended, and those checks are what is left when nobody is watching.
    ///
    /// What "edit" means still differs by agent, and the difference matters; each adapter says what
    /// its modes stand for, and what it cannot take on.
    public static let builtIn = AccessModes(registry: .builtIn)

    public init(registry: AgentRegistry) {
        self.init(
            Dictionary(uniqueKeysWithValues: registry.adapters.compactMap { adapter in
                adapter.acp.map { (adapter.id, $0.accessModes) }
            }),
            bounded: Dictionary(uniqueKeysWithValues: registry.adapters.compactMap { adapter in
                adapter.acp?.boundedAccessModes.map { (adapter.id, $0) }
            })
        )
    }
}
