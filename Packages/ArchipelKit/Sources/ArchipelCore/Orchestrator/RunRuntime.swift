import Foundation

/// How much an agent session may do without asking.
public enum AccessLevel: String, Sendable, Equatable {
    /// The planner: reads and searches freely, changes nothing.
    case explore
    /// Reviewers and read-only tasks.
    case readOnly
    /// Write tasks, inside the run's worktree.
    case edit
    /// Every role under `askEverything`: each tool call goes to the user.
    case ask
}

public struct ModelPreference: Sendable, Equatable {
    public var model: String?
    public var thoughtLevel: String?

    public init(model: String? = nil, thoughtLevel: String? = nil) {
        self.model = model
        self.thoughtLevel = thoughtLevel
    }
}

public struct AgentSessionRequest: Sendable, Equatable {
    public var sessionID: UUID
    public var runID: UUID
    public var role: RunRole
    public var taskID: String?
    public var agent: AgentKind
    public var workingDirectory: URL
    public var access: AccessLevel
    public var model: ModelPreference?
    /// Reopen this agent conversation instead of starting a new one.
    public var resumeAgentSessionID: String?

    public init(
        sessionID: UUID,
        runID: UUID,
        role: RunRole,
        taskID: String?,
        agent: AgentKind,
        workingDirectory: URL,
        access: AccessLevel,
        model: ModelPreference?,
        resumeAgentSessionID: String?
    ) {
        self.sessionID = sessionID
        self.runID = runID
        self.role = role
        self.taskID = taskID
        self.agent = agent
        self.workingDirectory = workingDirectory
        self.access = access
        self.model = model
        self.resumeAgentSessionID = resumeAgentSessionID
    }
}

public struct AgentSessionInfo: Sendable, Equatable {
    /// Nil when the agent has not said yet; it may follow as `agentSessionIDConfirmed`.
    public var agentSessionID: String?
    public var resolvedMode: String?
    public var resolvedModel: String?
    /// Anything the user should know about how the session was set up, such as a model fallback.
    public var notes: [String]

    public init(agentSessionID: String? = nil, resolvedMode: String? = nil, resolvedModel: String? = nil, notes: [String] = []) {
        self.agentSessionID = agentSessionID
        self.resolvedMode = resolvedMode
        self.resolvedModel = resolvedModel
        self.notes = notes
    }
}

public struct TurnResult: Sendable, Equatable {
    public var outcome: TurnOutcome
    public var text: String
    /// The structured block, when the agent delivered it through a channel other than the text.
    public var structured: Data?
    public var cost: Double?
    public var currency: String?

    public init(outcome: TurnOutcome, text: String = "", structured: Data? = nil, cost: Double? = nil, currency: String? = nil) {
        self.outcome = outcome
        self.text = text
        self.structured = structured
        self.cost = cost
        self.currency = currency
    }
}

public enum TurnOutcome: Sendable, Equatable {
    case endTurn
    case cancelled
    case maxTokens
    case refusal
    case failed(String)
    case processExited
    case signInRequired
}

public enum RuntimeEvent: Sendable {
    case permissionAsked(PermissionAsk)
    case permissionWithdrawn(id: String, sessionID: UUID)
    /// The agent asked the user something through a form and waits for the answer. Sent again
    /// when the question at the front changes.
    case questionAsked(sessionID: UUID, message: String)
    /// No question of the session is open any more: answered, put away or withdrawn.
    case questionsSettled(sessionID: UUID)
    case activity(sessionID: UUID)
    case agentSessionIDConfirmed(sessionID: UUID, id: String)
    case sessionEnded(sessionID: UUID)
    /// The user typed into the session's own composer, and the agent is at work on it.
    case userTurnStarted(sessionID: UUID)
    /// Such a turn ended.
    case userTurnFinished(sessionID: UUID, result: TurnResult)
}

/// The agent sessions a run drives. The app implements it over its chat sessions; tests script it.
@MainActor public protocol RunRuntime: AnyObject {
    /// Throws `RunRuntimeError.signInRequired` when the agent needs the user to sign in first.
    func startSession(_ request: AgentSessionRequest) async throws -> AgentSessionInfo
    /// Returns when the turn ends, however it ends. `displayedAs` is the one line the chat shows instead of the prompt.
    func runTurn(_ prompt: String, displayedAs: String?, in session: UUID) async -> TurnResult
    func cancelTurn(in session: UUID) async
    func endSession(_ session: UUID) async
    func respond(to askID: String, in session: UUID, optionID: String) async
    var events: AsyncStream<RuntimeEvent> { get }
}

public enum RunRuntimeError: Error, Equatable, Sendable {
    case signInRequired(String)
}

public protocol RunWorkspace: Sendable {
    var root: URL { get }
    /// The branch the worktree is on, nil when it is on none. Throws when that can't be told.
    func branch() async throws -> String?
    /// A SHA naming the working tree's current state, recorded per the run's checkpoint mode. When the
    /// calling task is cancelled nobody wants it any more, and nothing should be started for it.
    func checkpoint(mode: CheckpointMode, runID: UUID, index: Int, message: String) async throws -> String
    /// The files that differ between two checkpoints, nil when that can't be told.
    func changedFiles(from: String, to: String) async -> [String]?
    /// Whether the machine the worktree is on can be reached, now and with every change. Nil for this Mac.
    func reachability() -> AsyncStream<Bool>?
    /// For a worktree on another machine, where the root and then each of `paths` lead there, as
    /// `PermissionPolicy.decide(_:role:taskKind:autonomy:places:)` takes it. Empty when that can't be told.
    func places(of paths: [String]) async -> [[String]?]
}

extension RunWorkspace {
    public func changedFiles(from: String, to: String) async -> [String]? { nil }
    public func reachability() -> AsyncStream<Bool>? { nil }
    public func places(of paths: [String]) async -> [[String]?] { [] }
}
