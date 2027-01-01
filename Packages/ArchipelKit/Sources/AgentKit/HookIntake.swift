import ArchipelCore
import Foundation

/// Everything the app decides about a hook message once the socket has delivered it: which
/// messages count for their session at all, and what each one changes. The app only looks up the
/// session a message names and carries out the effects, in order.
public struct HookIntake: Sendable {
    /// What the app knows about the session a message names.
    public struct SessionFacts: Equatable, Sendable {
        public var agent: AgentKind
        /// The interface the session runs in now, which can differ from the one it was saved with.
        public var interface: SessionInterface
        /// A shell the user types into, not a script that only runs in one.
        public var isPlainShell: Bool
        /// The conversation id already saved with the session.
        public var agentSessionID: String?
        /// When the session's terminal last started its agent, or nil when it has not in this run.
        public var launchedAt: ContinuousClock.Instant?

        public init(
            agent: AgentKind,
            interface: SessionInterface,
            isPlainShell: Bool,
            agentSessionID: String?,
            launchedAt: ContinuousClock.Instant?
        ) {
            self.agent = agent
            self.interface = interface
            self.isPlainShell = isPlainShell
            self.agentSessionID = agentSessionID
            self.launchedAt = launchedAt
        }
    }

    /// One thing a message changes, for the session it names unless the case says otherwise.
    public enum Effect: Equatable, Sendable {
        /// Subscription limits, which belong to the account rather than the session.
        case recordUsage(ProviderUsage)
        /// The message comes from the user's own hook settings, about `agent` started by hand in a
        /// plain shell. The app tracks that agent apart from the session, and nothing else here
        /// applies to it.
        case userSettingsHook(agent: AgentKind)
        /// What the message says about whether `agent` runs the app's hooks.
        case hookTrust(HookTrustVerdict, agent: AgentKind)
        case model(String)
        case context(SessionContext)
        /// The context window is empty, so the reading and anything derived from it are stale.
        case contextCleared
        case transcriptPath(String)
        /// The conversation may have changed in a way no hook reports, an interruption included.
        case checkConversation
        /// Save this conversation id with the session, to resume it with later.
        case saveAgentSessionID(String)
        /// The agent's hooks reported a moment of the conversation.
        case conversationEvent
        case event(AgentEvent)
        /// The text of the prompt the user just submitted, for a title for the session. Not to be
        /// kept beyond that one request.
        case submittedPrompt(String)
        /// A turn of `agent` finished, and its limits are read from somewhere that has changed with it.
        case usageMayHaveChanged(agent: AgentKind)
    }

    public let registry: AgentRegistry
    /// Sessions whose agent has reported through its hooks since it last started.
    public private(set) var hookedSessions = HookedSessions()
    /// Keyed by adapter id. Trust is the agent's, not a session's.
    private var trust: [String: HookTrust] = [:]
    /// The limits each session's agent last reported, to tell its new readings from repeats.
    private var lastReadings: [UUID: ProviderUsage] = [:]

    public init(registry: AgentRegistry = .builtIn) {
        self.registry = registry
    }

    /// Forget that a session was heard from through its hooks, as when its agent starts again: it
    /// may be trusted differently this time, so it has to prove its hooks again.
    public mutating func forgetHooks(of id: UUID) {
        hookedSessions.reset(id)
        // A new process has asked the provider nothing yet, so its first reading is news.
        lastReadings[id] = nil
    }

    /// Its session was closed. The last reading stays: the agent can redraw once more on its way out,
    /// and limits it only repeats must not count as news then.
    public mutating func sessionClosed(_ id: UUID) {
        hookedSessions.reset(id)
    }

    /// What `message` changes, in the order the app has to apply it. `session` is nil when the
    /// session the message names no longer exists.
    public mutating func receive(
        _ message: HookMessage,
        session: SessionFacts?,
        now: ContinuousClock.Instant = .now
    ) -> [Effect] {
        var effects: [Effect] = []
        let decoded = message.decoded
        // Limits belong to the account, so a reading counts even if its session was closed meanwhile.
        if let reading = decoded.usage {
            let previous = lastReadings.updateValue(reading, forKey: message.sessionID)
            if Self.isNews(reading, after: previous) { effects.append(.recordUsage(reading)) }
        }
        guard let session else { return effects }
        // A chat's agent never gets the hook environment, so a hook naming a chat comes from the
        // terminal it replaced, which is on its way out and would only muddle the chat's status.
        if session.interface == .acp { return effects }
        if message.origin == .userSettings {
            // The user's hooks also fire for a hand-started agent in another agent's tab or a script
            // tab. Only plain shells track one. The session says nothing about which agent that is,
            // so it is whoever the source belongs to.
            if session.isPlainShell, let source = message.source, let adapter = registry.adapter(forHookSource: source) {
                effects.append(.userSettingsHook(agent: AgentKind(rawValue: adapter.id)))
            }
            return effects
        }
        // Archipel never launches a plain shell with hooks, so a launch hook here comes from an
        // older helper that sends no origin. Acting on it would save a Claude conversation id on
        // the shell session.
        if session.isPlainShell { return effects }
        let admission = hookedSessions.admit(message, agent: session.agent, registry: registry)
        // Admission has already turned away any agent the registry does not know.
        guard admission != .dropped, admission != .foreign, let adapter = registry.adapter(id: session.agent.rawValue)
        else { return effects }
        // Trust and limits are kept for the agent on this Mac. On another machine it is another
        // installation, maybe with another account, and its word must not count for this one.
        if !message.isFromMachine, let verdict = trust[adapter.id, default: HookTrust()].judge(
            message, admission: admission, adapter: adapter, launchedAt: session.launchedAt, now: now
        ) {
            effects.append(.hookTrust(verdict, agent: session.agent))
        }
        if let model = decoded.model { effects.append(.model(model)) }
        if let context = decoded.context {
            effects.append(.context(context))
        } else if decoded.clearsContext {
            effects.append(.contextCleared)
        }
        if let path = decoded.transcriptPath { effects.append(.transcriptPath(path)) }
        if decoded.conversationMayHaveChanged { effects.append(.checkConversation) }
        // An agent that has only started has no conversation on disk yet, and
        // resuming that id would fail. Wait for proof of a first turn.
        let hasConversation = Self.isOfMainConversation(decoded.event)
        // The workspace file outlives this check, and the id becomes a word on the agent's
        // command line at the next resume.
        if hasConversation, let agentSessionID = decoded.agentSessionID, session.agentSessionID != agentSessionID,
           adapter.acceptsSessionID(agentSessionID) {
            effects.append(.saveAgentSessionID(agentSessionID))
        }
        if hasConversation { effects.append(.conversationEvent) }
        if let event = decoded.event { effects.append(.event(event)) }
        if decoded.event == .promptSubmitted, let prompt = decoded.prompt { effects.append(.submittedPrompt(prompt)) }
        // The agent has just written the turn's token counts, and its limits with them, to wherever
        // the app reads them from.
        if !message.isFromMachine, adapter.capabilities.usage?.refresh != nil, case .turnFinished? = decoded.event {
            effects.append(.usageMayHaveChanged(agent: session.agent))
        }
        return effects
    }

    /// Whether the event is the main agent at work on a conversation.
    public static func isOfMainConversation(_ event: AgentEvent?) -> Bool {
        switch event {
        case .promptSubmitted, .activity, .toolStarted, .toolFinished, .backgroundTaskStarted, .attentionRequested, .requestClosed, .attentionReminder, .attentionPrepared,
             .turnFinished, .turnFailed: true
        default: false
        }
    }

    /// Whether `reading` holds numbers its agent learned since `previous`. An agent keeps the limits
    /// of its last reply and repeats them whenever it redraws, so an idle session would keep
    /// overwriting the account's limits with what they were when it last ran, even across a reset.
    /// A window that went missing is no news either: the agent drops one on its own once it resets.
    static func isNews(_ reading: ProviderUsage, after previous: ProviderUsage?) -> Bool {
        guard let previous, previous.provider == reading.provider else { return true }
        return reading.windows.contains { !previous.windows.contains($0) }
    }
}
