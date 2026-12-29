import ArchipelCore
import Foundation
import SandboxKit

/// Everything Archipel knows about one kind of agent: how to start and resume it, how its hooks
/// reach the app, and what the app may rely on while it runs. Adding an agent should mean adding an
/// adapter and registering it, not new branches in the app.
public protocol AgentAdapter: Sendable {
    /// Same string as the `AgentKind` raw value persisted with each session.
    var id: String { get }
    var displayName: String { get }
    var symbolName: String { get }
    /// The command name shown to the user and looked up on the PATH.
    var executableName: String { get }
    /// What the app looks for to tell whether the agent is installed. Defaults to `executableName`.
    var executableToLocate: String { get }
    var capabilities: AgentCapabilities { get }
    /// The envelope `source` values this adapter decodes.
    var hookSources: Set<String> { get }
    /// The subset of `hookSources` that only stands in for the agent's real hooks until those have
    /// reported. Messages from them are dropped once the session has been heard from through
    /// another source. Only meaningful with `LifecycleSource.hooksOnceSeen`.
    var fallbackHookSources: Set<String> { get }

    func launchCommand(for context: LaunchContext) -> LaunchCommand
    /// Nil when the agent cannot resume a conversation.
    func resumeCommand(for context: LaunchContext, agentSessionID: String) -> LaunchCommand?
    /// Nil drops the message entirely. A payload that is understood but carries no event should
    /// still come back, so the app learns the agent session id or the lifecycle from it.
    func decodeHook(source: String, payload: [String: Any], receivedAt date: Date) -> DecodedHook?
    /// What a desktop notification the agent printed to its terminal asks of the user. Only used
    /// while the session does not report through hooks, since hooks say the same with more detail,
    /// unless `announcesPromptsInTerminal`.
    func attentionReason(forTerminalNotification body: String) -> AttentionReason?
    /// Whether the terminal's notifications still count once the hooks report. True for an agent
    /// whose hooks describe a request before it is known whether the user will be asked: the
    /// notification is then the only sign that a prompt is on screen.
    var announcesPromptsInTerminal: Bool { get }
    /// A fresh conversation id for `SessionIDStrategy.presetByApp`, in whatever shape the agent accepts.
    func makePresetSessionID() -> String
    /// Whether `id` has the shape of this agent's conversation ids. Asked before an id from a hook
    /// is kept and again before one goes on a command line; see `AgentSessionID`.
    func acceptsSessionID(_ id: String) -> Bool
    /// The conversation's name inside the title the agent sets on its terminal, or nil when the
    /// title says nothing about it. The title is shown as is, minus leading status glyphs.
    func conversationTitle(fromTerminalTitle title: String) -> String?
    /// The agent names each conversation by itself within moments of the first prompt, through its
    /// terminal title and its chat alike. The app then writes no title of its own, which with an
    /// agent model would cost a model call per session only to be outranked. Defaults to false.
    var namesConversations: Bool { get }
    /// How the agent runs as a chat over the Agent Client Protocol. Nil when it only has a terminal.
    var acp: ACPSupport? { get }
    /// Reads what the agent writes to its transcript that no hook reports. Nil when the app has no
    /// reader for it.
    var transcriptReader: (any TranscriptReader)? { get }
    /// Lists the agent's conversations from its own files, for when no chat adapter is there to
    /// ask. Nil when the app has no reader for them.
    var localConversations: LocalConversations? { get }
    /// The model the launch arguments ask for, as typed, or nil when they leave it to the agent.
    /// Defaults to the last `--model X`, `--model=X` or `-m X`.
    func launchedModel(in arguments: [String]) -> String?
    /// What starts the agent with `prompt` already submitted as its first message. These come last on
    /// the command line, after the preset's arguments. Empty when the agent takes none, as for a shell.
    func initialPromptArguments(_ prompt: String) -> [String]
    /// Puts what the agent needs outside its command line into the support directory, such as a
    /// plugin it loads. Called once per app launch, before any session starts. Failing leaves the
    /// agent without it; `launchCommand(for:)` must then leave out whatever points at it.
    func prepare(_ context: PreparationContext)
    /// What the agent's trust of the app's hooks is bound to, given the helper's stable link, for an
    /// agent that only runs hooks the user trusted. The app remembers it while the agent's hooks
    /// report and shows them as active only while it still matches, so a different value means the
    /// user has to trust them again. Nil for an agent that runs its hooks without asking.
    func hookTrustToken(link: URL) -> String?
    /// Hooks the agent can take into the user's own config for sessions started by hand. Nil when
    /// it has none.
    var userSettingsHooks: UserSettingsHooks? { get }
    /// The labels `ProcessLabel` gives the agent's process, by which the app recognises the agent
    /// when the user starts it by hand in a shell tab. Empty, the default, leaves such a run a plain
    /// shell.
    ///
    /// The app did not launch a run found this way, so none of the flags or overrides from
    /// `launchCommand(for:)` apply to it. An adapter that declares labels must make
    /// `attentionReason(forTerminalNotification:)` correct for such a run, since without the user's
    /// own hooks the terminal's notifications are all the app hears from it.
    var processLabels: Set<String> { get }
    /// Where the user can get the agent when it is not installed. Nil when there is no page to send
    /// them to.
    var installURL: URL? { get }
    /// Presets seeded on a fresh install. The ids must be fixed; see `LaunchPreset.defaults`.
    var defaultPresets: [LaunchPreset] { get }
    /// The model and thinking level an orchestrated run gives this agent at each effort level.
    /// Empty leaves the agent on its own defaults at every level.
    var effortTiers: [RunEffort: RunEffortProfile.Tier] { get }
    /// What the agent itself writes outside the worktree, such as its config and state folders,
    /// for a session whose worktree only lets its processes write there. Without these the agent
    /// cannot save its conversation or settings. Empty, the default, gives it nothing beyond what
    /// every bounded process gets (see `BoundedLaunch.rules`).
    func sandboxRules(for context: SandboxContext) -> SandboxRules
    /// `command` as it should run inside the app's sandbox. macOS applies no sandbox inside
    /// another, so an agent that starts its commands in a sandbox of its own must be told not to,
    /// or every command fails. Unchanged, the default, for an agent with no sandbox of its own.
    func boundedLaunch(_ command: LaunchCommand) -> LaunchCommand
}

extension AgentAdapter {
    public var executableToLocate: String { executableName }
    public var fallbackHookSources: Set<String> { [] }
    public var announcesPromptsInTerminal: Bool { false }
    public var acp: ACPSupport? { nil }
    public var transcriptReader: (any TranscriptReader)? { nil }
    public var localConversations: LocalConversations? { nil }
    public var userSettingsHooks: UserSettingsHooks? { nil }
    public var processLabels: Set<String> { [] }
    public var installURL: URL? { nil }
    public var defaultPresets: [LaunchPreset] { [] }
    public var effortTiers: [RunEffort: RunEffortProfile.Tier] { [:] }
    public var namesConversations: Bool { false }

    public func sandboxRules(for context: SandboxContext) -> SandboxRules { SandboxRules() }

    public func boundedLaunch(_ command: LaunchCommand) -> LaunchCommand { command }

    public func prepare(_ context: PreparationContext) {}

    public func initialPromptArguments(_ prompt: String) -> [String] { [] }

    public func hookTrustToken(link: URL) -> String? { nil }

    public func launchedModel(in arguments: [String]) -> String? { LaunchedModel.name(in: arguments) }

    /// Nil when the agent cannot resume, no agent session id is known yet or the one that was
    /// saved does not look like an id; start fresh then.
    public func resumeCommand(for context: LaunchContext) -> LaunchCommand? {
        guard let agentSessionID = context.agentSessionID, acceptsSessionID(agentSessionID) else { return nil }
        return resumeCommand(for: context, agentSessionID: agentSessionID)
    }

    public func acceptsSessionID(_ id: String) -> Bool { AgentSessionID.isPlainWord(id) }

    /// The conversation id in a hook payload, or nil when the value is not one this agent could
    /// have produced.
    func sessionID(_ value: Any?) -> String? {
        HookDecoder.nonEmptyString(value).flatMap { acceptsSessionID($0) ? $0 : nil }
    }

    public func decodeHook(source: String, payload: [String: Any], receivedAt date: Date) -> DecodedHook? { nil }

    public func makePresetSessionID() -> String { UUID().uuidString.lowercased() }

    public func conversationTitle(fromTerminalTitle title: String) -> String? {
        // Agents put a status glyph or spinner character in front of the name.
        let name = String(title.drop { !($0.isLetter || $0.isNumber) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}

public struct AgentCapabilities: Sendable {
    public var sessionID: SessionIDStrategy
    public var lifecycle: LifecycleSource
    /// The session is an agent prompt the app may type text into. A shell would run it.
    public var acceptsPrompts: Bool
    /// `ApprovalPrompt` can read the agent's approval prompt from its screen.
    public var answersApprovalsInTerminal: Bool
    public var usage: UsageReporting?
    /// The status line or hooks of the agent's terminal sessions report its context window. A chat
    /// reports it whatever this says.
    public var reportsContextInTerminal: Bool
    /// Hooks report subagents starting and stopping, so a turn is not over while they run.
    public var tracksSubagents: Bool
    /// Can run on this Mac for a project on another machine, with tools that act over there; see
    /// RemoteClaudeKit. The machine's settings say whether it does.
    public var canWorkFromThisMac: Bool
    /// Example arguments shown in an empty preset field.
    public var presetPlaceholder: String
    /// Extra settings the app shows for this agent, in this order.
    public var settingsSections: [AgentSettingsSection]

    public init(
        sessionID: SessionIDStrategy,
        lifecycle: LifecycleSource,
        acceptsPrompts: Bool,
        answersApprovalsInTerminal: Bool,
        usage: UsageReporting?,
        reportsContextInTerminal: Bool,
        tracksSubagents: Bool,
        canWorkFromThisMac: Bool = false,
        presetPlaceholder: String,
        settingsSections: [AgentSettingsSection]
    ) {
        self.sessionID = sessionID
        self.lifecycle = lifecycle
        self.acceptsPrompts = acceptsPrompts
        self.answersApprovalsInTerminal = answersApprovalsInTerminal
        self.usage = usage
        self.reportsContextInTerminal = reportsContextInTerminal
        self.tracksSubagents = tracksSubagents
        self.canWorkFromThisMac = canWorkFromThisMac
        self.presetPlaceholder = presetPlaceholder
        self.settingsSections = settingsSections
    }

    /// True when hooks report the whole lifecycle (start, attention, finish) from the first moment.
    /// Without that, the app has to infer those moments from the terminal and from the user looking
    /// at the session.
    public var reportsLifecycleThroughHooks: Bool { lifecycle == .hooks }
}

/// Where the agent's own conversation id, needed to resume, comes from.
public enum SessionIDStrategy: Sendable {
    /// The app picks a fresh id before the first launch and passes it in, so the session can be
    /// resumed later without waiting for a hook.
    case presetByApp
    /// The agent picks one and a hook reports it.
    case reportedByHook
    /// Nothing to resume.
    case none
}

/// What tells the app that a turn started, needs the user, or finished.
public enum LifecycleSource: Sendable {
    /// Hooks, always.
    case hooks
    /// The terminal until the session's first hook arrives, hooks from then on. For an agent whose
    /// hooks only run once the user has trusted them.
    case hooksOnceSeen
    /// Only the terminal: its title, notifications and bell.
    case terminal
}

/// The subscription limits an agent reports, which the status bar shows.
public struct UsageReporting: Sendable {
    /// Whose limits these are. Readings are kept per provider, so agents on one account share them.
    public var provider: UsageProvider
    /// The short name the status bar gives the subscription.
    public var name: String
    /// When the first reading comes in, finishing "<name> reports its limits ...".
    public var firstReading: String
    /// Nil when readings only arrive with the agent's hooks, live while a session runs.
    public var refresh: UsageRefresh?

    public init(provider: UsageProvider, name: String, firstReading: String, refresh: UsageRefresh?) {
        self.provider = provider
        self.name = name
        self.firstReading = firstReading
        self.refresh = refresh
    }
}

/// Reads an agent's limits again at any time, from where it leaves them on disk.
public struct UsageRefresh: Sendable {
    /// Where the limits are read from, finishing "Read <name>'s limits from ... again".
    public var source: String
    /// The newest reading, or nil when there is none. `environment` is the user's login shell
    /// environment laid over the app's own, which is where the agent's sessions get theirs, so its
    /// files are looked for where those sessions write them. Reads files, so keep it off the main
    /// actor.
    public var read: @Sendable (_ environment: [String: String]) -> ProviderUsage?

    public init(source: String, read: @escaping @Sendable (_ environment: [String: String]) -> ProviderUsage?) {
        self.source = source
        self.read = read
    }
}

extension AgentKind {
    /// The built-in adapter for this kind; anything unknown runs as a plain shell.
    public var adapter: any AgentAdapter {
        AgentRegistry.builtIn.adapter(id: rawValue) ?? ShellAdapter()
    }
}
