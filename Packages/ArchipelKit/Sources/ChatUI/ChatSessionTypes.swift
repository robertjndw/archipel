import ACPKit
import ArchipelCore
import Foundation

extension ChatSession {
    /// Where the chat is in its life. The transcript stays readable in every phase.
    public enum Phase: Sendable, Equatable {
        /// Getting the agent ready; nothing can be sent yet.
        case starting(StartStep)
        /// Connected, with a session open. Whether a turn runs is `isTurnRunning`.
        case ready
        /// Something needs the user, or a retry, before the chat can go on.
        case failed(ChatFailure)
        /// The agent process is gone.
        case ended(ChatEnding)

        public var isReady: Bool {
            if case .ready = self { true } else { false }
        }

        public var isStarting: Bool {
            if case .starting = self { true } else { false }
        }
    }

    /// What starting is busy with, for the view to describe.
    public enum StartStep: Sendable, Equatable {
        /// Looking up how to run the agent.
        case preparing
        /// Downloading or installing the agent's chat adapter. `fraction` is nil when the
        /// installer cannot tell (npm installs).
        case installing(agentName: String, fraction: Double?)
        /// Starting the process and opening the session.
        case connecting
        /// Reading back an earlier conversation.
        case restoringHistory
        /// Waiting on `authenticate(methodId:)`. `cancelStart()` goes back to asking.
        case signingIn
    }

    /// Something the owner hears about. Map `.agent` straight onto the session's status; the rest
    /// are facts to store.
    public enum Event: Sendable, Equatable {
        /// `.sessionStarted`, `.promptSubmitted`, `.activity` (throttled), `.attentionRequested`
        /// with `.permission` or `.question`, `.attentionSettled`, `.turnFinished`, `.turnFailed` and
        /// `.processExited`. Also `.launched` when a start that failed is tried again.
        /// Never sent for history that is being replayed, nor for what an agent did while the app was closed: of that the owner
        /// hears once how things stand. `.turnInterrupted` comes when the user stopped the turn, or
        /// when one from an earlier run turns out to be lost with its agent.
        case agent(AgentEvent)
        /// The agent's own session id, sent once the first prompt got an update or a result: an
        /// agent that merely started has no conversation worth resuming. Not sent for the id the
        /// chat was restored from, which the owner already has.
        case agentSessionIDConfirmed(String)
        case titleChanged(String)
        /// Context window use, in tokens.
        case usageChanged(used: Int, size: Int)
        /// The agent told the user something, now added to `agentNotices`. Never sent for history.
        case agentNotice(ChatAgentNotice)
        /// The agent or its journal has text that counted as unsent. Drop any copy saved for the next run, or
        /// it would show up in the composer again.
        case unsentTextTaken
        /// The chat stopped and needs the user (sign-in) or a retry. Also sent when the failure
        /// happened before any process existed, so the owner can leave its "starting" state.
        case failed(ChatFailure)
    }

    /// How long the agent gets for the steps that wait on it. Tests shorten them.
    public struct Timing: Sendable {
        /// For `initialize`, `session/new` and `session/resume`.
        public var request: Duration
        /// For `session/load`, which replays the whole conversation first and can take a while.
        public var loadSession: Duration
        /// How long a turn may go on after `cancel()` before Stop can end it by stopping the agent.
        public var cancelGrace: Duration
        /// How long a reply without a prompt may be silent before it counts as over. Only a
        /// fallback, and long because the agent is also silent while it thinks.
        public var followUpQuiet: Duration
        /// How long to wait for a reply to a task that ended during the last turn.
        public var followUpPickup: Duration
        /// How long to wait after a reply ended, in case the next one starts right away.
        public var followUpSettle: Duration
        /// Minimum time between two updates of streamed text. One frame at 120 Hz is enough to merge bursts.
        /// With 33 ms, streaming looked choppy.
        public var textInterval: Duration

        public init(
            request: Duration = .seconds(30), loadSession: Duration = .seconds(60), cancelGrace: Duration = .seconds(5),
            followUpQuiet: Duration = .seconds(90), followUpPickup: Duration = .seconds(10),
            followUpSettle: Duration = .milliseconds(1500), textInterval: Duration = .milliseconds(8)
        ) {
            self.request = request
            self.loadSession = loadSession
            self.cancelGrace = cancelGrace
            self.followUpQuiet = followUpQuiet
            self.followUpPickup = followUpPickup
            self.followUpSettle = followUpSettle
            self.textInterval = textInterval
        }
    }

    /// Everything a session needs from its owner. Tests swap `resolveLaunch` and `connect`.
    public struct Configuration: Sendable {
        /// The agent's name as the user knows it, such as "Claude Code".
        public var agentName: String
        /// The absolute directory the agent works in, as the app knows it: for one on another machine
        /// the path of its remote URL. `folder` has the name the agent gets.
        public var workingDirectory: String
        /// The agent's session id to restore, or nil to start a new conversation.
        public var existingAgentSessionID: String?
        public var clientInfo: Implementation
        /// Produces the process to start, reporting install progress on the way. Normally
        /// `ChatLauncher.resolve`; a `ChatLaunchError` becomes a matching `ChatFailure`.
        public var resolveLaunch: @Sendable (_ progress: @escaping @Sendable (ChatLauncher.Progress) -> Void) async throws -> ChatLaunch
        /// Starts the process. Defaults to `ChatAgentConnection.spawn`.
        public var connect: ChatAgentConnector
        /// Looks for the agent this chat had in an earlier run of the app, before one is started.
        /// Nil when there is none to go on with. For an agent that goes on without the app.
        public var continuation: (@Sendable () async -> ChatContinuation?)?
        /// Whether the agent's machine can be reached: now, and again with every change. The chat
        /// waits while it can't, and no clock runs. Nil for an agent on this Mac.
        public var reachability: (@Sendable () -> AsyncStream<Bool>)?
        /// Replaces the ways to sign in that the agent names, for when those can't work where it runs.
        public var signInMethods: (@Sendable ([AuthMethod]) -> [AuthMethod])?
        public var timing: Timing
        /// Lists the working directory's files for @ mentions, as relative paths without what
        /// git ignores. Defaults to asking git. When it throws, as git does outside a repository,
        /// the session walks the folder itself. An owner that knows git is missing should throw
        /// without running it, or every call opens the system's install dialog.
        public var listFiles: @Sendable (_ folder: URL) async throws -> [String] = WorktreeFileIndex.gitFiles
        /// Where images pasted into the composer are saved. Nil for a chat nobody types into.
        public var pastedImages: PastedImages?
        /// See `ACPClient.initialize(clientInfo:rendersTerminalOutput:features:)`.
        public var rendersTerminalOutput = false
        /// What the chat advertises to the agent, as `ChatOpener` decides it for the chat's
        /// purpose. Empty by default, so a session nobody looks at, such as one that only reads
        /// the model list, asks for nothing it would not show.
        public var features: ClientFeatures = []
        /// The MCP servers to give the agent, asked once for each attempt to open a session so a
        /// retry or restart sees edited settings, and so secret values are read as late as
        /// possible. Servers the agent cannot reach are left out of what is sent.
        public var mcpServers: @Sendable () async -> [MCPServer] = { [] }

        public init(
            agentName: String,
            workingDirectory: String,
            existingAgentSessionID: String? = nil,
            clientInfo: Implementation,
            resolveLaunch: @escaping @Sendable (_ progress: @escaping @Sendable (ChatLauncher.Progress) -> Void) async throws -> ChatLaunch,
            connect: @escaping ChatAgentConnector = ChatAgentConnection.spawn,
            timing: Timing = Timing()
        ) {
            self.agentName = agentName
            self.workingDirectory = workingDirectory
            self.existingAgentSessionID = existingAgentSessionID
            self.clientInfo = clientInfo
            self.resolveLaunch = resolveLaunch
            self.connect = connect
            self.timing = timing
        }
    }
}

/// Why a chat cannot go on, phrased for the user.
public struct ChatFailure: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        /// The agent wants a sign-in. Agent-type methods go through `authenticate(methodId:)`;
        /// terminal-type ones are run by the app in a terminal, built by
        /// `ChatSession.terminalSignInLaunch(for:)`, followed by `retry(afterSignIn: true)`.
        case signInRequired(agentMethods: [AuthMethod], terminalMethods: [AuthMethod])
        case nodeMissing
        case installFailed
        case couldNotStart
        /// The user stopped the start.
        case canceled
        /// The agent runs but answered with `error` when asked for the conversation, which may work
        /// another time.
        case couldNotRestore(error: String)
        /// The agent speaks a protocol version this app does not.
        case unsupportedProtocolVersion(Int)
    }

    public var reason: Reason
    /// A short headline, such as "Sign In to Claude Code".
    public var title: String
    /// One or two sentences on what happened and what to do.
    public var message: String
    /// The end of the agent's error output, when it has something to say. Monospaced material.
    public var details: String?

    public init(reason: Reason, title: String, message: String, details: String? = nil) {
        self.reason = reason
        self.title = title
        self.message = message
        self.details = details
    }

    /// The sign-in request for `methods` from the agent's `initialize`, split by who runs them.
    /// Methods of a type this app does not know are left out.
    public static func signInRequired(agentName: String, methods: [AuthMethod]) -> ChatFailure {
        ChatFailure(
            reason: .signInRequired(
                agentMethods: methods.filter { $0.type == .agent },
                terminalMethods: methods.filter { $0.type == .terminal }
            ),
            title: String(localized: "Sign In to \(agentName)"),
            message: String(localized: "\(agentName) needs you to sign in before it can answer.")
        )
    }

    /// What the failure does to the session's status. Nil when the user canceled the start.
    public var statusEvent: AgentEvent? {
        switch reason {
        case .canceled: nil
        case .signInRequired: .attentionRequested(.question, message: title)
        case .nodeMissing, .installFailed, .couldNotStart, .couldNotRestore, .unsupportedProtocolVersion: .startFailed(message: title)
        }
    }

    /// The agent could not be prepared, started or initialized.
    static func couldNotStart(agentName: String, message: String, details: String? = nil) -> ChatFailure {
        ChatFailure(reason: .couldNotStart, title: String(localized: "Can't Start \(agentName)"), message: message, details: details)
    }

    /// The agent answered a request to load or resume the conversation with an error.
    static func couldNotRestore(agentName: String, error: String, details: String? = nil) -> ChatFailure {
        ChatFailure(
            reason: .couldNotRestore(error: error),
            title: String(localized: "Can't Restore Conversation"),
            message: String(localized: "\(agentName) reported an error while loading it. You can try again, or leave it as it is and start a new one."),
            details: [error, details].compactMap(\.self).joined(separator: "\n\n")
        )
    }

    /// The agent answered `initialize` with a protocol `version` this app does not speak.
    static func unsupportedProtocolVersion(_ version: Int, agentName: String) -> ChatFailure {
        ChatFailure(
            reason: .unsupportedProtocolVersion(version),
            title: String(localized: "This Version of \(agentName) Is Not Supported"),
            message: String(localized: "\(agentName) uses chat protocol version \(version), but Archipel supports version \(ACPClient.protocolVersion). Updating Archipel or \(agentName) may help.")
        )
    }
}

/// How the agent process ended, phrased for the user.
public struct ChatEnding: Sendable, Equatable {
    /// The exit status when the process exited normally; nil when it was killed by a signal or
    /// the connection closed without an exit being seen.
    public var exitCode: Int32?
    /// True when the chat was shut down on purpose or the agent exited with status 0.
    public var isClean: Bool
    public var message: String
    /// The end of the agent's error output after an unclean exit.
    public var details: String?

    public init(exitCode: Int32?, isClean: Bool, message: String, details: String? = nil) {
        self.exitCode = exitCode
        self.isClean = isClean
        self.message = message
        self.details = details
    }
}

/// A tool call the agent wants the user to allow. Answer with `ChatSession.respond(to:optionId:)`.
public struct ChatPermissionRequest: Sendable, Equatable, Identifiable {
    /// The JSON-RPC id of the agent's request.
    public let id: JSONRPCID
    /// Build the buttons from each option's `kind` and `name`; option ids differ per agent.
    public var options: [PermissionOption]
    /// The best picture of the call: what the transcript knows, with the request's own fields on
    /// top. Codex's request carries little more than the id, so the diff comes from the transcript.
    public var toolCall: ToolCall
    /// The tool call exactly as the request sent it.
    public var requestedToolCall: ToolCallUpdate
    /// The subagent that asks, by its session id; nil for the chat's own agent. Its call is in
    /// that subagent's transcript.
    public var subagentID: String?
    /// When it came, counted with the chat's elicitations, so the two kinds queue as one.
    var arrival = 0

    public init(id: JSONRPCID, options: [PermissionOption], toolCall: ToolCall, requestedToolCall: ToolCallUpdate, subagentID: String? = nil) {
        self.id = id
        self.options = options
        self.toolCall = toolCall
        self.requestedToolCall = requestedToolCall
        self.subagentID = subagentID
    }
}

/// One setting the composer shows as a menu or a toggle: a config option, or the agent's legacy
/// modes when it sends no config options.
public struct ChatControl: Sendable, Equatable, Identifiable {
    public enum Value: Sendable, Equatable {
        /// `current` is the chosen value, nil when the agent reported one that is not a choice.
        case select(current: String?, groups: [ChoiceGroup])
        case toggle(Bool)
    }

    /// A run of choices; `name` is nil for an ungrouped list.
    public struct ChoiceGroup: Sendable, Equatable {
        public var name: String?
        public var choices: [ConfigOptionValue]

        public init(name: String?, choices: [ConfigOptionValue]) {
            self.name = name
            self.choices = choices
        }
    }

    /// The id of the control made from legacy modes. Pass it to `setControl` like any other.
    public static let modeFallbackID = "archipel.mode"

    public var id: String
    public var name: String
    public var description: String?
    /// The agent's category; nil or `.unknown` is common, so do not rely on it for layout.
    public var category: ConfigOptionCategory?
    public var value: Value

    public init(id: String, name: String, description: String? = nil, category: ConfigOptionCategory?, value: Value) {
        self.id = id
        self.name = name
        self.description = description
        self.category = category
        self.value = value
    }

    /// The chosen value of a select; nil for a toggle and for a value that is not a choice.
    var currentValue: String? {
        guard case let .select(current, _) = value else { return nil }
        return current
    }

    /// The display name of the current choice, for a menu's label.
    public var currentChoiceName: String? {
        guard case let .select(current?, groups) = value else { return nil }
        return groups.lazy.flatMap(\.choices).first { $0.value == current }?.name
    }
}

/// Something the agent told the user while the chat was open, such as a rate limit coming up.
public struct ChatAgentNotice: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var severity: NoticeSeverity
    public var title: String
    public var description: String?

    public init(id: UUID = UUID(), severity: NoticeSeverity, title: String, description: String? = nil) {
        self.id = id
        self.severity = severity
        self.title = title
        self.description = description
    }
}

/// A prompt waiting for the running turn to end.
public struct QueuedPrompt: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var text: String
    public var attachments: [URL]
    /// What the transcript shows in place of the text.
    var displayedAs: String?

    public init(id: UUID = UUID(), text: String, attachments: [URL] = []) {
        self.id = id
        self.text = text
        self.attachments = attachments
    }
}
