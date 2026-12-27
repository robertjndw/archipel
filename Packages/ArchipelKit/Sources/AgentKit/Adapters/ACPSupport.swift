import ArchipelCore

/// How an agent runs as a chat over the Agent Client Protocol instead of in a terminal.
public struct ACPSupport: Sendable, Equatable {
    /// The agent's id in the ACP registry, which is where its adapter program and version come from.
    public var registryID: String
    public var launch: Launch
    /// The CLI and the ACP agent store one conversation under one id, so a session can move between
    /// the terminal and the chat without losing it.
    public var sharesConversationIDs: Bool
    /// Set on top of the inherited environment when the chat's agent process starts. Never holds
    /// `ARCHIPEL_SESSION_ID` or `ARCHIPEL_SOCKET`: terminal sessions report through hooks that need
    /// them, and a chat reports through the protocol, so a hook reaching the app would count twice.
    public var environment: [String: String]
    /// Ask the agent to report command output and exits in a tool call's `_meta`. Claude's agent
    /// then says when a command left in the background exits, which is the only way to know.
    public var rendersTerminalOutput: Bool
    /// The agent's adapter shows its subagents as sessions of their own, the way the protocol
    /// describes, once the client says it can take them. Off unless the adapter is known to: one
    /// that is told so may stop reporting subagents the way the chat shows them without it.
    public var exposesSubagents: Bool
    /// Which of the agent's mode ids fit each level of access an orchestrated run gives a role,
    /// tried in order against the modes the agent offers. A level without an entry cannot be served
    /// by this agent.
    ///
    /// No entry names a mode whose point is to skip the agent's own checks: a run works unattended,
    /// and those checks are what is left when nobody is watching. What "edit" means still differs by
    /// agent, so each adapter says what its entries stand for.
    public var accessModes: [AccessLevel: [String]]
    /// `accessModes` for a run whose worktree only lets its agents write there, for an agent with
    /// modes that cannot work inside the app's sandbox. Nil when `accessModes` all do.
    public var boundedAccessModes: [AccessLevel: [String]]?
    /// Appended to the chat's agent process arguments when its worktree only lets it write there.
    /// The chat's counterpart of `AgentAdapter.boundedLaunch(_:)`, for turning off a sandbox the
    /// agent would otherwise try to apply inside the app's.
    public var boundedArguments: [String]
    /// Set on top of everything else for the same case as `boundedArguments`.
    public var boundedEnvironment: [String: String]
    /// A JSON object sent as `_meta` when the chat sets up its session, for the same case as
    /// `boundedArguments`: for an agent whose adapter takes the setting only per session.
    public var boundedSessionMeta: String?
    /// Arguments for the agent's CLI to sign in with a code entered in any browser, for an agent on
    /// another machine that would otherwise open a browser over there. Nil when it doesn't need that.
    public var deviceSignInArguments: [String]?

    public enum Launch: Sendable, Equatable {
        /// The agent's own CLI speaks ACP when started with these arguments.
        case cli(arguments: [String])
        /// A separate adapter program from the registry. `cliExecutableVariable` names the
        /// environment variable through which the adapter is told where the user's own CLI is, when
        /// it has one.
        case registry(cliExecutableVariable: String?)
    }

    public init(
        registryID: String,
        launch: Launch,
        sharesConversationIDs: Bool,
        environment: [String: String] = [:],
        rendersTerminalOutput: Bool = false,
        exposesSubagents: Bool = false,
        accessModes: [AccessLevel: [String]] = [:],
        boundedAccessModes: [AccessLevel: [String]]? = nil,
        boundedArguments: [String] = [],
        boundedEnvironment: [String: String] = [:],
        boundedSessionMeta: String? = nil,
        deviceSignInArguments: [String]? = nil
    ) {
        self.registryID = registryID
        self.launch = launch
        self.sharesConversationIDs = sharesConversationIDs
        self.environment = environment
        self.rendersTerminalOutput = rendersTerminalOutput
        self.exposesSubagents = exposesSubagents
        self.accessModes = accessModes
        self.boundedAccessModes = boundedAccessModes
        self.boundedArguments = boundedArguments
        self.boundedEnvironment = boundedEnvironment
        self.boundedSessionMeta = boundedSessionMeta
        self.deviceSignInArguments = deviceSignInArguments
    }
}
