import Foundation

/// What the `archipel` command and the app say to each other over the control socket: the client
/// sends one request as a line of JSON, the app answers with one line and closes the connection.
///
/// The two can be from different versions for a while, since an update replaces the app's bundle
/// under sessions that go on running. So keys are only ever added, and a request the app cannot
/// read is answered in words rather than by hanging up.
public enum ControlProtocol {
    public static let version = 1
    /// The socket's name in the app's support directory, next to the hook socket.
    public static let socketName = "control.sock"
    /// The socket that sessions bounded to their worktree are given instead, next to the other.
    /// The app tells the two apart by which one a request came in on, since nothing in a request
    /// can be trusted to say where it came from, and bounded sessions' sandboxes deny the other.
    public static let boundedSocketName = "control-bounded.sock"
    /// Names the socket for what the app starts, so a command reaches the app its session runs in
    /// and not another build that is open beside it.
    public static let socketVariable = "ARCHIPEL_CONTROL_SOCKET"
    /// The command's full path, for a shell whose profile replaces the PATH it was given.
    public static let executableVariable = "ARCHIPEL_CLI"
    /// A prompt is the only long thing in a request, and it ends up on a command line.
    public static let maxPromptBytes = 128 << 10
    public static let maxRequestBytes = 1 << 20
}

public struct ControlRequest: Codable, Equatable, Sendable {
    public var version: Int
    /// Where the command was run, as an absolute path. Project and worktree default to the ones
    /// that hold it.
    public var workingDirectory: String
    public var command: ControlCommand

    public init(version: Int = ControlProtocol.version, workingDirectory: String, command: ControlCommand) {
        self.version = version
        self.workingDirectory = workingDirectory
        self.command = command
    }
}

/// A project or worktree is named by its id, its path (absolute, the client resolves relative
/// ones) or a name that fits only one. Nil stands for the one the command was run in.
public enum ControlCommand: Codable, Equatable, Sendable {
    case status
    case listWorktrees(ListWorktrees)
    case createWorktree(CreateWorktree)
    case removeWorktree(RemoveWorktree)
    case listSessions(ListSessions)
    case startSession(StartSession)
    case open(Open)

    public struct ListWorktrees: Codable, Equatable, Sendable {
        public var project: String?
        public var all: Bool

        public init(project: String? = nil, all: Bool = false) {
            self.project = project
            self.all = all
        }
    }

    public struct CreateWorktree: Codable, Equatable, Sendable {
        public var project: String?
        /// Nil has the app make up a name.
        public var branch: String?
        /// Check out a branch that exists, locally or as `origin/name`, instead of creating one.
        public var existing: Bool
        /// Starts an agent in the new worktree. Nil starts none.
        public var agent: AgentLaunch?
        public var focus: Bool

        public init(project: String? = nil, branch: String? = nil, existing: Bool = false, agent: AgentLaunch? = nil, focus: Bool = false) {
            self.project = project
            self.branch = branch
            self.existing = existing
            self.agent = agent
            self.focus = focus
        }
    }

    public struct RemoveWorktree: Codable, Equatable, Sendable {
        public var worktree: String
        public var deleteBranch: Bool
        public var force: Bool

        public init(worktree: String, deleteBranch: Bool = false, force: Bool = false) {
            self.worktree = worktree
            self.deleteBranch = deleteBranch
            self.force = force
        }
    }

    public struct ListSessions: Codable, Equatable, Sendable {
        public var worktree: String?
        public var all: Bool

        public init(worktree: String? = nil, all: Bool = false) {
            self.worktree = worktree
            self.all = all
        }
    }

    public struct StartSession: Codable, Equatable, Sendable {
        public var worktree: String?
        public var agent: AgentLaunch
        public var focus: Bool

        public init(worktree: String? = nil, agent: AgentLaunch = AgentLaunch(), focus: Bool = false) {
            self.worktree = worktree
            self.agent = agent
            self.focus = focus
        }
    }

    /// There are no raw arguments here on purpose. An agent in a sandbox can reach the socket, and
    /// must not be able to start another with flags the user never chose.
    public struct AgentLaunch: Codable, Equatable, Sendable {
        /// An agent's id, such as `claude`. Nil is the user's default agent.
        public var agent: String?
        /// The name or id of one of the user's presets for the agent.
        public var preset: String?
        public var prompt: String?

        public init(agent: String? = nil, preset: String? = nil, prompt: String? = nil) {
            self.agent = agent
            self.preset = preset
            self.prompt = prompt
        }
    }

    public struct Open: Codable, Equatable, Sendable {
        public var target: Target
        public var worktree: String?
        public var focus: Bool

        public init(target: Target, worktree: String? = nil, focus: Bool = false) {
            self.target = target
            self.worktree = worktree
            self.focus = focus
        }

        public enum Target: Codable, Equatable, Sendable {
            case file(path: String, line: Int?, column: Int?)
            /// `http` and `https` only.
            case web(url: String)
        }
    }
}

public struct ControlResponse: Codable, Equatable, Sendable {
    public var version: Int
    /// Nil exactly when `error` is set.
    public var result: ControlResult?
    public var error: ControlError?

    public init(version: Int = ControlProtocol.version, result: ControlResult) {
        self.version = version
        self.result = result
    }

    public init(version: Int = ControlProtocol.version, error: ControlError) {
        self.version = version
        self.error = error
    }
}

public struct ControlError: Error, Codable, Equatable, Sendable {
    public var message: String
    /// What an ambiguous name could have meant, one per line of the error.
    public var candidates: [String]

    public init(_ message: String, candidates: [String] = []) {
        self.message = message
        self.candidates = candidates
    }
}

/// What a command came to. Only the parts that belong to the command are set, and `--json` prints
/// the value as it is, so renaming anything in here breaks people's scripts.
public struct ControlResult: Codable, Equatable, Sendable {
    public var status: Status?
    public var worktrees: [WorktreeInfo]?
    /// The worktree that was created.
    public var worktree: WorktreeInfo?
    public var removed: Removed?
    public var sessions: [SessionInfo]?
    /// The session that was started.
    public var session: SessionInfo?
    /// The path or address that was opened.
    public var opened: String?
    /// What went differently than asked without stopping the command.
    public var warnings: [String]?

    public init(
        status: Status? = nil,
        worktrees: [WorktreeInfo]? = nil,
        worktree: WorktreeInfo? = nil,
        removed: Removed? = nil,
        sessions: [SessionInfo]? = nil,
        session: SessionInfo? = nil,
        opened: String? = nil,
        warnings: [String]? = nil
    ) {
        self.status = status
        self.worktrees = worktrees
        self.worktree = worktree
        self.removed = removed
        self.sessions = sessions
        self.session = session
        self.opened = opened
        self.warnings = warnings
    }

    public struct Status: Codable, Equatable, Sendable {
        public var appVersion: String
        /// Where the command was run, when that is in a tracked worktree.
        public var project: String?
        public var worktree: WorktreeInfo?
        public var workingSessions: Int
        public var waitingSessions: Int
        public var failedSessions: Int
        public var agents: [AgentInfo]

        public init(appVersion: String, project: String? = nil, worktree: WorktreeInfo? = nil, workingSessions: Int, waitingSessions: Int, failedSessions: Int = 0, agents: [AgentInfo]) {
            self.appVersion = appVersion
            self.project = project
            self.worktree = worktree
            self.workingSessions = workingSessions
            self.waitingSessions = waitingSessions
            self.failedSessions = failedSessions
            self.agents = agents
        }
    }

    public struct AgentInfo: Codable, Equatable, Sendable {
        public var id: String
        public var name: String
        public var isDefault: Bool
        public var presets: [String]

        public init(id: String, name: String, isDefault: Bool, presets: [String]) {
            self.id = id
            self.name = name
            self.isDefault = isDefault
            self.presets = presets
        }
    }

    public struct WorktreeInfo: Codable, Equatable, Sendable {
        public var id: UUID
        public var project: String
        /// As the machine the folder is on spells it.
        public var path: String
        /// The name of the other machine the folder is on, nil for this Mac. There, `path` names
        /// nothing here, and only `id` or `branch` can be passed back.
        public var machine: String?
        /// Nil for a detached HEAD or a folder without git.
        public var branch: String?
        public var isMain: Bool
        public var sessions: Int
        /// Files with uncommitted changes, when the app has counted them.
        public var changes: Int?

        public init(id: UUID, project: String, path: String, machine: String? = nil, branch: String?, isMain: Bool, sessions: Int, changes: Int? = nil) {
            self.id = id
            self.project = project
            self.path = path
            self.machine = machine
            self.branch = branch
            self.isMain = isMain
            self.sessions = sessions
            self.changes = changes
        }
    }

    public struct Removed: Codable, Equatable, Sendable {
        public var path: String
        /// See `WorktreeInfo.machine`.
        public var machine: String?
        public var branch: String?
        public var branchDeleted: Bool

        public init(path: String, machine: String? = nil, branch: String?, branchDeleted: Bool) {
            self.path = path
            self.machine = machine
            self.branch = branch
            self.branchDeleted = branchDeleted
        }
    }

    public struct SessionInfo: Codable, Equatable, Sendable {
        public var id: UUID
        public var title: String
        public var agent: String
        public var worktree: UUID
        public var worktreePath: String
        /// See `WorktreeInfo.machine`.
        public var machine: String?
        public var state: State
        /// Why the session is not running, when it did not start or ended in an error.
        public var detail: String?

        public init(id: UUID, title: String, agent: String, worktree: UUID, worktreePath: String, machine: String? = nil, state: State, detail: String? = nil) {
            self.id = id
            self.title = title
            self.agent = agent
            self.worktree = worktree
            self.worktreePath = worktreePath
            self.machine = machine
            self.state = state
            self.detail = detail
        }

        public enum State: String, Codable, Sendable {
            case notStarted = "not-started"
            case starting
            case working
            /// Waiting for the user to answer or approve something.
            case needsInput = "needs-input"
            /// The last turn, or the process itself, ended in an error.
            case failed
            /// At its prompt, with nothing running.
            case idle
            case exited
        }
    }
}
