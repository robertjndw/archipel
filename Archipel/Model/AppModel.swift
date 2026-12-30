import AgentKit
import AppKit
import ArchipelCore
import ChatUI
import ControlKit
import EditorUI
import GitKit
import Observation
import RemoteFolderKit
import RemoteKit
import SuggestionKit
import TerminalKit
import UISupport

@Observable
final class AppModel {
    private(set) var workspace: Workspace
    private(set) var activities: [Session.ID: SessionActivity] = [:] {
        didSet {
            stayAwake.agentsWorking = hasWorkingSessions
            refreshAttention()
        }
    }
    /// What needs the user across all islands, and per island. Kept up to date where `activities`
    /// and `workspace` change, so the status bar, the menu bar icon, the Dock badge and the island
    /// switcher read a stored value instead of each walking every session in their view bodies.
    private(set) var workspaceAttention = AttentionSummary.zero
    @ObservationIgnored private var dockAttentionRequest: Int?
    private(set) var islandAttention: [Island.ID: AttentionSummary] = [:]
    /// One per window of the workspace, in the same order. See WindowModel.
    private(set) var windowModels: [WindowModel] = []
    /// Closed windows whose panes are still mounted. A window waiting for one of their worktrees
    /// has to wait for those views too; see `WindowModel.isMountedElsewhere(_:)`.
    private(set) var closingWindows: [WindowModel] = []
    /// See AppModel+Windows.
    @ObservationIgnored let worktreeFlight = WorktreeFlight()
    @ObservationIgnored var skipsWorktreeFlight = false
    /// `workspace.activeWindowID`, kept apart so that views reading the active window are not
    /// invalidated by every write of the workspace.
    /// Set from the loaded workspace in `init`.
    private(set) var activeWindowID = WindowPlace.ID()
    var terminals: [Session.ID: TerminalSession] = [:]
    /// Sessions shown as a chat, from the moment their launch starts. A chat that failed or ended
    /// stays here, since its view is where the user reads why and tries again. See AppModel+Chat.
    var chats: [Session.ID: ChatSession] = [:]
    /// Chats replaced by a restart or a switch, or of a closed tab, until their agent has stopped.
    /// See AppModel+Chat.
    @ObservationIgnored var stoppingChats: [Session.ID: Task<Void, Never>] = [:]
    /// The agents' earlier conversations, per agent and worktree. See AppModel+History.
    @ObservationIgnored let chatHistories: ChatHistories
    /// The agents' chat adapters as Settings shows them; see `chatAdapterStatus(for:on:)`.
    @ObservationIgnored var chatAdapterStatuses: [ChatAdapterPlace: ChatAdapterStatus] = [:]
    /// A chat's terminal sign-in, shown in the chat's place until it ends. See AppModel+SignIn.
    var signIns: [Session.ID: SignInRun] = [:]
    @ObservationIgnored var signInWatches: [Session.ID: Task<Void, Never>] = [:]
    var launchFailures: [Session.ID: String] = [:]
    /// Counts the launches asked for per session. A launch waits for the login PATH, and a restart
    /// or Run in that time asks for another one with a different command; only the latest may start.
    @ObservationIgnored var launchGenerations: [Session.ID: Int] = [:]
    /// The glow each worktree row last played. Not persisted, so nothing glows after a launch.
    private(set) var statusPulses: [Worktree.ID: StatusPulseCount] = [:]
    /// Glows of worktrees whose row is not in the sidebar. A collapsed project plays them on its
    /// header, an island other than the selected one on its button in the switcher.
    private(set) var projectPulses: [Project.ID: StatusPulseCount] = [:]
    private(set) var islandPulses: [Island.ID: StatusPulseCount] = [:]
    /// Also keeps the glows that wait for the app to come back to the front.
    @ObservationIgnored private var statusRouter = StatusRouter()
    @ObservationIgnored private var awaitedPulsesTask: Task<Void, Never>?
    @ObservationIgnored private var subagentExpiry: (date: Date, task: Task<Void, Never>)?
    /// Shown as an alert, one message at a time. Assigning while another message is still up puts
    /// the new one in line instead of replacing what the user has not read yet (a failed save
    /// arriving on top of a startup problem, say); dismissing the alert, which sets this to nil,
    /// brings up the next.
    var problem: String? {
        didSet {
            guard !isArrangingProblems else { return }
            if let shown = oldValue, let next = problem {
                guard next != shown else { return }
                isArrangingProblems = true
                problem = shown
                isArrangingProblems = false
                // A failure that repeats (every save while the disk is full) is worth saying once.
                if !queuedProblems.contains(next) { queuedProblems.append(next) }
            } else if oldValue != nil, problem == nil, !queuedProblems.isEmpty {
                presentNextProblemSoon()
            }
            if problem == nil {
                problemWindowID = nil
            } else if oldValue == nil {
                problemWindowID = activeWindowID
            }
        }
    }
    /// The window the alert for `problem` came up in. It stays there: an alert that hopped to
    /// whichever window the user clicked next would vanish from under them.
    private var problemWindowID: WindowPlace.ID?
    /// Where the alert for `problem` shows, nil while there is none.
    var problemWindow: WindowModel? {
        guard problem != nil else { return nil }
        return problemWindowID.flatMap(window(id:)) ?? activeWindow
    }
    @ObservationIgnored private var queuedProblems: [String] = []
    @ObservationIgnored private var isArrangingProblems = false

    let git = GitClient()
    /// Open file buffers. They live here and not in the editor views because
    /// a view only exists while its tab is selected.
    let documents = FileDocumentStore()
    let diffViewers = DiffViewerStore()
    /// Pages of web tabs, for the same reason as `documents`.
    let webPages = WebPageStore()
    /// Orchestrator runs, for the same reason as `documents`: a run goes on while its tab is not shown.
    let orchestrator = OrchestratorStore()
    /// The models each agent offers, for the pickers that choose one outside a session.
    let modelCatalogs: AgentModelCatalogStore
    /// The MCP servers defined in Settings.
    let mcpServers: MCPServerStore
    /// The machines set up in Settings, and the connections to them. A variable so a preview can
    /// stand in some that are connected.
    var remoteMachines: RemoteMachineStore
    /// Pushes and pulls for projects on machines, with this Mac's login.
    let gitRelay: GitRelay
    /// The sessions on other machines that have a terminal here.
    var remoteSessions: [Session.ID: RemoteSessionState] = [:]
    /// What is known here of chats whose agents run on machines, for going on with them.
    let remoteChatsDirectory: URL
    /// The machines looked through for agents of closed tabs since the app started.
    @ObservationIgnored var sweptMachines: Set<UUID> = []
    /// Machines whose left over runs were removed since the app started.
    @ObservationIgnored var sweptRunMachines: Set<UUID> = []
    /// The machines whose sessions report here now, see `isOutOfTouch(_:doing:)`.
    @ObservationIgnored var heardMachines = HeardMachines()
    /// The last look at which agents each machine has.
    @ObservationIgnored var programLooks: [UUID: MachineProgramLook] = [:]
    /// Set while a look at what an agent there did is planned. Not part of `remoteSessions`, which every
    /// visible pane observes: an agent reports several times a second.
    @ObservationIgnored var remoteLooks: [Session.ID: Task<Void, Never>] = [:]
    /// What each agent's chats reported they can do.
    let chatFacts: AgentChatFacts
    /// Builds the generator behind Smart Suggestions. See AppModel+Suggestions. A variable so a preview
    /// can stand in an unavailable one.
    @ObservationIgnored var makeSuggestionGenerator: @MainActor (AppModel) -> any TextGenerator
    /// The hidden sessions an agent model writes suggestions in. See AgentModelGenerator.
    @ObservationIgnored let agentSuggestions = AgentSuggestionSessions()
    /// Short lines for the sessions' last messages. See AppModel+AttentionLine.
    let attentionLineState = AttentionLineState()
    /// Diff review comments of every worktree. Kept here for the same reason as `documents`.
    let reviewComments: ReviewCommentStore
    /// Projects with a New Worktree still being created. Observed so the command stays disabled and
    /// the project header shows progress until git is done.
    var placeholderCreations: Set<Project.ID> = []
    /// Folders git is deleting, by `Project.worktreeKey`. Their rows are gone, and until git is done the
    /// sidebar would suggest them as worktrees to add.
    var removingWorktreePaths: Set<String> = []
    /// Worktrees on their way into the archive, and archived ones on their way back. Observed so
    /// the menus and the archive list can say so until git is done. See AppModel+Archive.
    var archivingWorktrees: Set<Worktree.ID> = []
    var restoringWorktrees: Set<Worktree.ID> = []
    /// The line above the island switcher about the last archive. Nil most of the time.
    var archiveNotice: ArchiveNotice?
    @ObservationIgnored var archiveNoticeExpiry: Task<Void, Never>?
    /// The one that is undoing or redoing right now. See AppModel+Undo.
    @ObservationIgnored weak var undoManagerAtWork: UndoManager?
    /// The window a tab is being dragged in. Kept for the whole app, since every other window has to
    /// refuse that tab: it belongs to its worktree, which is open in one window at a time.
    var tabDragWindowID: WindowPlace.ID?
    /// Archived worktrees being deleted from the archive, which may not be restored meanwhile.
    var deletingArchivedWorktrees: Set<Worktree.ID> = []
    /// The last archive, restore or deletion from the archive, which the next one waits for.
    @ObservationIgnored var archiveQueue: Task<Void, Never>?
    /// The signed-in user's GitHub repositories as last listed, kept so the clone sheet shows
    /// them at once the next time it opens and refreshes behind them. Nil until listed once.
    var gitHubRepositories: [GitHubRepository]?
    var gitHubAccess = GitHubAccess.unknown
    /// How gh clones, which decides the URL a picked repository is cloned from.
    var gitHubCloneProtocol = GitHubProtocol.https
    @ObservationIgnored var gitHubRepositoryRefresh: Task<Void, Never>?
    /// Where each project's origin points. The clone sheet uses it to spot repositories already
    /// here, the project menu to link to them. Projects without a network origin are in
    /// `checkedProjectRemotes` only.
    var projectRemotes: [Project.ID: GitRemote] = [:]
    @ObservationIgnored var checkedProjectRemotes: Set<Project.ID> = []
    let settings: AppSettings
    let devServers = DevServerMonitor()
    let resources = ResourceMonitor()
    let stayAwake = StayAwake()
    /// The latest subscription limits per provider, for the status bar. See AppModel+Usage.
    var usage: [UsageProvider: ProviderUsage] = UsageArchive.load()
    /// How full each Claude session's context window is, and when its prompt cache goes cold. Only
    /// in memory: Claude sends the context again as soon as a resumed session draws its status line.
    /// See AppModel+Context.
    var sessionContexts: [Session.ID: SessionContext] = [:]
    /// The model each Claude session reports. Kept apart from the context because the status line
    /// names it before the first reply and keeps naming it after /clear.
    var sessionModels: [Session.ID: String] = [:]
    /// The model the arguments of a terminal launch picked, for the time before the agent reports one
    /// and for agents that never do. Recorded at launch so a later change of the default preset does
    /// not rename a tab that is still running on the old one.
    var launchedModels: [Session.ID: String] = [:]
    var promptCaches: [Session.ID: PromptCacheState] = [:]
    @ObservationIgnored var promptCacheReads: [Session.ID: Task<Void, Never>] = [:]
    /// Images for projects whose icon is a file or was found in the repository. See `loadIcon(of:)`.
    var projectIcons: [Project.ID: NSImage] = [:]
    /// The known editors found on this Mac, in `ExternalEditor.known` order. Looked up at launch and
    /// whenever the app comes forward, since menus and tab bars read it in their bodies.
    private(set) var installedEditors: [ExternalEditor] = []
    /// The agents the app can start and the hooks it understands.
    let agentRegistry = AgentRegistry.builtIn
    /// The agents whose executable is on the login PATH, here and on each machine, for dimming the ones
    /// that are not. Holds every agent until the PATH is known, so nothing is dimmed on a guess.
    var agentAvailability = AgentAvailability(onThisMac: Set(AgentRegistry.builtIn.adapters.map(\.id)))
    /// Lookups overlap (timer, activation, a changed executable path); only the latest may apply.
    @ObservationIgnored private var agentAvailabilityGeneration = 0
    /// False on a Mac without Xcode or the Command Line Tools; see `DeveloperTools`. Nothing may
    /// start git then, or the system's install dialog comes up.
    private(set) var isGitAvailable = true
    /// Opens the window of a place, or brings it forward if it is open. Set by the app, which is the
    /// only place that can reach the scene's `openWindow`; see AppModel+Windows.
    @ObservationIgnored var openWindowScene: ((WindowPlace.ID) -> Void)?
    /// Set once the saved windows have been asked for at launch.
    @ObservationIgnored var didRestoreWindows = false
    /// Set when the app quits. AppKit closes every window after that, which must not forget them.
    @ObservationIgnored var isShuttingDown = false
    /// The frame of the window a new one was opened from. Without a saved frame the new window is
    /// placed next to it.
    @ObservationIgnored var windowFrameSources: [WindowPlace.ID: NSRect] = [:]
    /// The commands the palette offers in a window. Set by the app, which owns the actions the menu
    /// bar shares with the palette and what they need from the scene.
    @ObservationIgnored var paletteCommands: ((WindowModel) -> [PaletteCommand])?

    /// The script a session runs instead of its agent. Not persisted, unlike `Session.script`: after
    /// a relaunch a script tab is a plain shell until the user runs the script again, so a setup
    /// script or dev server never starts by itself.
    var scriptSessions: [Session.ID: ScriptRun] = [:]
    /// Review comments and prompts waiting for their target session to be ready for input, by session.
    /// Observed for `isSendingPullRequestFeedback(in:)`.
    var pendingReviews: [Session.ID: PendingReview] = [:]
    /// Worktrees whose pull request feedback is being fetched for an agent. Observed, so the menu
    /// item that started it stays disabled until the logs are in and a second click can't send twice.
    var feedbackInFlight: Set<Worktree.ID> = []
    /// Counts pull request feedback pasted into an agent, by worktree. The inspector shows a
    /// confirmation when it goes up.
    var feedbackDeliveries: [Worktree.ID: Int] = [:]
    /// The first message of a session started from an issue, until the agent has it. In memory only:
    /// issue text can be long and private, and a relaunched app must not send it again.
    @ObservationIgnored var initialPrompts: [Session.ID: String] = [:]
    @ObservationIgnored var unsentPrompts = UnsentPrompts()
    /// The last issue list of each project. Add Worktree shows it right away, so the rows don't
    /// jump when the fresh list arrives.
    @ObservationIgnored var lastIssues: [Project.ID: [Issue]] = [:]
    @ObservationIgnored var terminalStartTimes: [Session.ID: ContinuousClock.Instant] = [:]
    /// Agents the user started by hand in shell tabs. See AppModel+DetectedAgents.
    var runtimeAgents: [Session.ID: RuntimeAgentState] = [:]
    @ObservationIgnored var progressTurns: [Session.ID: ProgressTurn] = [:]
    @ObservationIgnored var progressChecks: [Session.ID: Task<Void, Never>] = [:]
    /// See AppModel+Interruptions.
    @ObservationIgnored var interruptionWatches: [Session.ID: InterruptionWatch] = [:]
    /// Terminals whose prompt was typed into and not sent since.
    @ObservationIgnored var halfTypedPrompts: Set<Session.ID> = []
    /// See AppModel+BackgroundTasks.
    @ObservationIgnored var taskWatches: [Session.ID: BackgroundTaskWatch] = [:]
    @ObservationIgnored var taskWatchLoop: Task<Void, Never>?
    @ObservationIgnored var foregroundChecks: [Session.ID: Task<Void, Never>] = [:]

    /// What git says about each worktree, and the push, pull, fetch or commit running in it. The one
    /// place the sidebar, the menus, the sheets and the Changes tab read it from; see AppModel+GitStatus.
    @ObservationIgnored lazy var gitStates = makeGitStates()
    /// Everything `git worktree list` reported per project at the last refresh. Suggestions are
    /// derived from it on read, so adding or dismissing one updates the sidebar without a git call.
    var gitWorktrees: [Project.ID: [GitWorktreeEntry]] = [:]
    /// Tracked worktrees whose folder was deleted behind our back.
    var missingWorktrees: Set<Worktree.ID> = []
    @ObservationIgnored var worktreeDiscoveryGeneration = 0
    @ObservationIgnored var worktreeDiscoveryInFlight = false
    @ObservationIgnored var missingFolderCheckInFlight = false
    @ObservationIgnored var missingFolderCheckRequested = false
    /// Counts the branch switches made in the app, per worktree. A branch name git reported before
    /// a switch must not be written after it; see `refreshBranches()`.
    @ObservationIgnored var branchGenerations: [Worktree.ID: Int] = [:]
    @ObservationIgnored private var branchRefresh = (inFlight: false, queued: false)
    @ObservationIgnored var gitRefresh = GitRefreshState()
    @ObservationIgnored var gitWatch = GitWatchState()
    let store: WorkspaceStore
    /// Internal for the sign-in terminals of AppModel+SignIn, which are not sessions of their own.
    let terminalApp: TerminalApp?
    /// False when Ghostty failed to start; chats still work then, terminals do not.
    var hasTerminalEngine: Bool { terminalApp != nil }
    /// Where chats get their agents from; nil in previews, which must never download or start one.
    let chatAgents: ChatAgentSources?
    /// The Ghostty colors the panes draw around terminals; nil without a terminal engine.
    private(set) var terminalColors: TerminalColors?
    let hookServer: HookServer
    /// False when the hook server could not start. Another Archipel may be listening on the socket
    /// then, and it would take this one's hooks for its own sessions.
    private(set) var ownsHookSocket = false
    /// Answers the `archipel` command; see AppModel+Control. Made the first time it is started, so
    /// a user who turned the command off never has a socket, and never in previews.
    @ObservationIgnored private var controlServer: ControlServer?
    /// True while the control server listens. False when the command is turned off or the server
    /// could not start, and sessions are then told that there is nothing to reach.
    private(set) var ownsControlSocket = false
    /// The same for the socket bounded sessions are given, started and stopped with the other
    /// while Worktree Boundaries are on and never while they are off. What a request on it starts
    /// is bounded too; see `AppModel+Control`.
    @ObservationIgnored private var boundedControlServer: ControlServer?
    private(set) var ownsBoundedControlSocket = false
    /// The stable link to the bundled `archipel` command, or nil when it could not be created. What
    /// the user puts on their own PATH points here, so it keeps working when the app moves.
    let commandLineLink: URL?
    private let commandLineExecutableURL: URL
    /// Hooks in the user's own config of each agent that offers them, for that agent started by hand
    /// in a shell tab. In registry order.
    let userSettingsHooks: [UserSettingsHooksController]
    let notifier: AttentionNotifier
    /// Inert unless `startLiveActivity()` is called, which only the real init does.
    let liveActivity = LiveActivityController()
    /// Most recently focused tabs first, for Ctrl-Tab. Not observed: nothing on screen draws from it
    /// until the switcher opens, and it changes on every focus move.
    @ObservationIgnored private(set) var recentTabs = RecentTabs(
        ids: (UserDefaults.standard.stringArray(forKey: AppModel.recentTabsKey) ?? []).compactMap(UUID.init(uuidString:))
    )
    private static let recentTabsKey = "recentTabIDs"
    let hookExecutableURL: URL
    /// The helper's stable link, or nil when it could not be created. An agent that remembers what
    /// the user trusted by command line (`AgentAdapter.hookTrustToken(link:)`) must not have its
    /// hooks point into the app bundle.
    private let stableHookURL: URL?
    /// Sessions whose agent has reported through its hooks since it last started. A copy of the
    /// intake's, written only when it changes: Claude's status line sends a message on every
    /// redraw, and views that read this would otherwise re-render with each one.
    private(set) var hookedSessions = HookedSessions()
    @ObservationIgnored private var hookIntake = HookIntake()
    /// One title request per session and conversation; see `suggestTitle(for:fromPrompt:)`.
    @ObservationIgnored var titleSuggestionRequests: [Session.ID: UUID] = [:]
    private(set) var loginPATH: Task<String, Never>
    /// See `refreshLoginEnvironment(force:)`.
    @ObservationIgnored private var loginShellRefresh = LoginShellRefresh(profiles: [:])
    @ObservationIgnored private var loginShellRequest: Task<Void, Never>?
    var eventTasks: [Session.ID: Task<Void, Never>] = [:]
    private var saveTask: Task<Void, Never>?
    /// When the oldest change not yet on disk was made.
    @ObservationIgnored private var unsavedSince: ContinuousClock.Instant?
    /// AppKit can post an activation twice in a row; this keeps the second one from repeating the work.
    @ObservationIgnored private var isAppActive = false
    /// False when the workspace file could not be read or comes from a newer version. Saving then
    /// would replace the user's real data with the empty default.
    private(set) var canSave = true
    /// False in previews, which must not read or write the real runs.
    var persistsRuns: Bool { canSave }
    /// Where each run keeps its file, next to the workspace file.
    var runsDirectory: URL {
        store.fileURL.deletingLastPathComponent().appending(path: "orchestrator", directoryHint: .isDirectory)
    }
    /// True from a launch that quarantined the workspace file until the user has put something into
    /// the empty workspace that replaced it. Saving is on then, but the worktrees are missing only
    /// from the stand-in, and the review comments kept for them must outlive it: restoring the
    /// backup should bring them back.
    @ObservationIgnored private var isStandInWorkspace = false

    /// Where this build keeps its workspace, socket and tips.
    static var supportDirectory: URL {
        // Debug builds use their own folder so they can run next to the installed
        // app. Sharing it would mean sharing the workspace file, and the hook server
        // unlinks any socket already at its path, so the installed app would stop
        // getting agent status. ARCHIPEL_SUPPORT_DIR is for throwaway runs.
        #if UITESTS
        // The UI test build is a Debug build under another bundle id. Launched without
        // ARCHIPEL_SUPPORT_DIR it must still stay away from the Debug build's workspace and socket.
        let supportFolder = "Archipel UI Tests"
        #elseif DEBUG
        let supportFolder = "Archipel Dev"
        #else
        let supportFolder = "Archipel"
        #endif
        return ProcessInfo.processInfo.environment["ARCHIPEL_SUPPORT_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? URL.applicationSupportDirectory.appending(path: supportFolder, directoryHint: .isDirectory)
    }

    init() {
        let support = Self.supportDirectory
        settings = AppSettings()
        modelCatalogs = AgentModelCatalogStore(defaults: .standard)
        chatFacts = AgentChatFacts(defaults: .standard)
        chatHistories = ChatHistories(defaults: .standard)
        mcpServers = MCPServerStore(defaults: .standard, secrets: SecretStoreFactory.live(supportDirectory: support))
        remoteMachines = RemoteMachineStore(defaults: .standard)
        gitRelay = GitRelay(
            root: support.appending(path: "remote-git", directoryHint: .isDirectory), approvals: RemoteMachineStore.approvedAddresses(in: .standard)
        )
        remoteChatsDirectory = support.appending(path: "remote-chats", directoryHint: .isDirectory)
        makeSuggestionGenerator = SuggestionGeneratorFactory.live(for:)
        store = WorkspaceStore(fileURL: support.appending(path: "workspace.json"))
        // A file of its own next to the workspace: comments are no part of its schema, and a damaged
        // comments file must never be a reason to quarantine the workspace.
        reviewComments = ReviewCommentStore(fileURL: support.appending(path: "review-comments.json"))
        hookServer = HookServer(socketURL: support.appending(path: "hook.sock"))
        notifier = AttentionNotifier(center: .current())
        hookExecutableURL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/archipel-hook")
        let helperLink = HelperLink(supportDirectory: support, bundledHelper: hookExecutableURL)
        // Before any session starts, so the first launch of an agent that trusts hooks by command
        // line already has a link to point them at, and finds whatever its adapter puts in place.
        stableHookURL = (try? helperLink.refresh()) == nil ? nil : helperLink.url
        commandLineExecutableURL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/archipel-cli")
        let commandLink = HelperLink(supportDirectory: support, bundledHelper: commandLineExecutableURL, name: HelperLink.commandLineName)
        commandLineLink = (try? commandLink.refresh()) == nil ? nil : commandLink.url
        let preparation = PreparationContext(supportDirectory: support) { Bundle.main.url(forResource: $0, withExtension: $1) }
        for adapter in AgentRegistry.builtIn.adapters { adapter.prepare(preparation) }
        userSettingsHooks = Self.makeUserSettingsHooks(helperLink: helperLink, socketURL: hookServer.socketURL, settings: settings)
        let loginPATH = Task.detached { await LoginEnvironment.resolvePATH() }
        self.loginPATH = loginPATH
        // git starts hooks, git-lfs and gpg, which a Dock launch does not find any more than `gh`.
        GitClient.resolveSearchPATH { await loginPATH.value }
        loginShellRefresh = LoginShellRefresh(profiles: Self.shellProfiles())
        #if UITESTS
        // The tests discard real files. Kept inside the throwaway support folder, they go away
        // with it instead of piling up in the Trash of whoever runs the tests.
        GitClient.discardInto(Self.supportDirectory.appending(path: "Trash", directoryHint: .isDirectory))
        #endif
        chatAgents = ChatAgentSources(supportDirectory: support)
        // A chat agent is a child process on the other end of a pipe. One that dies while the app
        // writes to it would otherwise take the whole app down with SIGPIPE instead of failing the
        // write, which the chat reports as a lost connection.
        signal(SIGPIPE, SIG_IGN)

        var problems: [String] = []
        do {
            workspace = try store.load()
        } catch WorkspaceStore.LoadError.quarantined(let backup) {
            // The damaged file is out of the way, so saving the new workspace overwrites nothing.
            workspace = Workspace()
            isStandInWorkspace = true
            // The comments go by worktree, so they are pruned as soon as the user starts over with
            // a project. A copy next to the backup keeps the two restorable together.
            let comments = support.appending(path: "review-comments.json")
            let name = "review-comments" + String(backup.lastPathComponent.dropFirst("workspace".count))
            try? FileManager.default.copyItem(at: comments, to: backup.deletingLastPathComponent().appending(path: name))
            problems.append(String(localized: "The workspace file was damaged, so Archipel started with an empty workspace; the old file was kept at \(backup.path)."))
        } catch WorkspaceStore.LoadError.newerSchema {
            workspace = Workspace()
            canSave = false
            problems.append(String(localized: "The workspace was saved by a newer version of Archipel, so it is shown empty and nothing you change will be saved until you update Archipel."))
        } catch {
            workspace = Workspace()
            canSave = false
            problems.append(String(localized: "The workspace couldn't be read (\(error.localizedDescription)), so it is shown empty and nothing you change will be saved."))
        }
        // Ghostty reads this once at startup to find its terminfo and shell integration.
        if let resources = Bundle.main.resourceURL?.appending(path: "ghostty").path {
            setenv("GHOSTTY_RESOURCES_DIR", resources, 1)
        }
        do {
            terminalApp = try TerminalApp()
        } catch {
            terminalApp = nil
            problems.append(String(localized: "The terminal engine failed to start (\(error.localizedDescription)), so no session can run."))
        }
        do {
            try hookServer.start()
            ownsHookSocket = true
        } catch {
            problems.append(String(localized: "Agent status reporting couldn't start (\(String(describing: error))), so the sidebar can't show whether agents are working, waiting or done."))
        }
        if settings.commandLineToolEnabled, let failure = startControlServer() { problems.append(failure) }
        // Before anything below starts git. A few milliseconds, once.
        isGitAvailable = DeveloperTools.isGitInstalled()
        // On first launch the tour says it, with a button to install it.
        if !isGitAvailable, settings.hasSeenWelcome || !workspace.islands.allSatisfy(\.projects.isEmpty) { problems.append(Self.gitMissingMessage) }
        problem = Self.startupMessage(for: problems)
        activeWindowID = workspace.activeWindowID
        windowModels = workspace.windows.map { WindowModel(id: $0.id, app: self) }
        if problem != nil { problemWindowID = activeWindowID }

        notifier.onOpenSession = { [weak self] id in self?.jump(to: id) }
        notifier.onResponse = { [weak self] response in self?.answer(response) }
        notifier.start()
        startLiveActivity()
        observeActivation()
        observeWindows()
        Task { [weak self, messages = hookServer.messages] in
            for await message in messages {
                self?.receive(message)
            }
        }
        refreshAttention()
        removeStaleClaudeSessions()
        // Never the newest version, so it need not be done before a chat starts one.
        if let installer = chatAgents?.installer {
            Task(priority: .utility) { await installer.removeOldVersions(newest: ChatLauncher.newest) }
        }
        for id in sessionIDsOnScreen { ensureRunning(id) }
        openVisibleWebPages()
        loadOrchestratorRuns()
        removeOrphanedRuns(in: .thisMac(known: Set(remoteMachines.machines.map(\.id))))
        if let id = activeWindow.focusedTab?.id { recentTabs.visit(id) }
        refreshInstalledEditors()
        refreshAgentAvailability()
        refreshBranches()
        refreshWorktreeDiscovery()
        refreshGitStatus(lookingUpPullRequests: true)
        startGitWatching()
        remoteMachines.isEnabled = { [settings] in settings.remoteMachinesEnabled }
        remoteMachines.isInUse = { [weak self] in self?.isInUse($0) ?? false }
        remoteMachines.onConnected = { [weak self] in self?.machineConnected($0) }
        remoteMachines.onMoved = { [weak self] in self?.machineMoved($0) }
        remoteMachines.onRemoved = { [weak self] in self?.machineRemoved($0) }
        followMachines()
        GitClient.relay(through: gitRelay) { [weak self] in await self?.askAboutAddress($0) }
        webPages.machineBehind = { [weak self] in self?.machineBehind($0) }
        webPages.openLink = { [weak self] in self?.openLink($0, fromWebTab: $1) }
        webPages.windowShowing = { [weak self] in self?.windowShowing(webTab: $0) }
        removeWebsitesOfRemovedMachines()
        connectMachinesInUse()
        if let known = everyKnownChat { RemoteChatAgent.removeJournals(in: remoteChatsDirectory, keeping: known) }
        loadProjectIcons()
        for adapter in agentRegistry.usageReporters { refreshUsage(of: adapter) }
        watchSessionInteraction()
        devServers.start(sources: { [weak self] in self?.devServerSources() ?? [:] },
                           remote: { [weak self] in self?.remotePlace(of: $0) },
                           processIDs: { [weak self] in self?.resources.processIDs ?? [:] },
                           agentProcesses: { [weak self] in self?.chats.compactMapValues(\.agentProcessID) ?? [:] },
                           forwardedPorts: { [weak self] in self?.forwardedPorts ?? [] })
        resources.onScan = { [weak self] in self?.reconcileDetectedAgents() }
        resources.start { [weak self] in self?.resourceSources() ?? [:] }
        terminalApp?.acceptsDroppedText = { [weak self] in !(self?.isInternalDragPayload($0) ?? false) }
        terminalColors = terminalApp?.colors
        terminalApp?.onColorsChange = { [weak self] in self?.terminalColors = $0 }
        for hooks in userSettingsHooks { hooks.refreshAtLaunch() }
    }

    private static func makeUserSettingsHooks(helperLink: HelperLink, socketURL: URL, settings: AppSettings) -> [UserSettingsHooksController] {
        AgentRegistry.builtIn.adapters.compactMap { adapter in
            adapter.userSettingsHooks.map {
                UserSettingsHooksController(agentID: adapter.id, hooks: $0, helperLink: helperLink, socketURL: socketURL, settings: settings)
            }
        }
    }

    func userSettingsHooks(for agentID: String) -> UserSettingsHooksController? {
        userSettingsHooks.first { $0.agentID == agentID }
    }

    #if DEBUG
    /// For SwiftUI previews and unit tests. Starts no terminal engine, hook socket, notifier, monitors
    /// or git refreshes and saves only into `folder`, if given one, so it can't touch the real workspace file or
    /// take the socket from a running Archipel. Use `showGitForPreview`, set `usage` etc. on the result when a
    /// preview needs them.
    init(
        preview workspace: Workspace,
        activities: [Session.ID: SessionActivity] = [:],
        launchFailures: [Session.ID: String] = [:],
        savingIn folder: URL? = nil
    ) {
        let scratch = folder ?? URL.temporaryDirectory.appending(path: "ArchipelPreview-\(UUID().uuidString)", directoryHint: .isDirectory)
        store = WorkspaceStore(fileURL: scratch.appending(path: "workspace.json"))
        hookServer = HookServer(socketURL: scratch.appending(path: "hook.sock"))
        notifier = AttentionNotifier(center: nil)
        hookExecutableURL = scratch.appending(path: "archipel-hook")
        commandLineExecutableURL = scratch.appending(path: "archipel-cli")
        commandLineLink = nil
        reviewComments = ReviewCommentStore()
        terminalApp = nil
        chatAgents = nil
        loginPATH = Task { "/usr/bin:/bin" }
        canSave = folder != nil
        // Its own suite, so flipping a toggle in the canvas never reaches the Debug app's defaults.
        // Cleared first so every preview starts from the default settings.
        let defaults = UserDefaults(suiteName: "ArchipelPreview")!
        defaults.removePersistentDomain(forName: "ArchipelPreview")
        settings = AppSettings(defaults: defaults)
        modelCatalogs = AgentModelCatalogStore(defaults: nil, catalogs: AgentModelCatalog.previews)
        chatFacts = AgentChatFacts(defaults: nil)
        chatHistories = ChatHistories(defaults: nil)
        mcpServers = MCPServerStore(defaults: defaults, secrets: MemorySecretStore())
        remoteMachines = RemoteMachineStore(defaults: defaults)
        gitRelay = GitRelay(root: scratch.appending(path: "remote-git"))
        remoteChatsDirectory = scratch.appending(path: "remote-chats", directoryHint: .isDirectory)
        makeSuggestionGenerator = { _ in FakeGenerator(reply: SuggestionGeneratorFactory.fakeReply) }
        stableHookURL = nil
        userSettingsHooks = Self.makeUserSettingsHooks(
            helperLink: HelperLink(supportDirectory: scratch, bundledHelper: hookExecutableURL),
            socketURL: hookServer.socketURL,
            settings: settings
        )
        self.workspace = workspace
        activeWindowID = workspace.activeWindowID
        self.activities = activities
        self.launchFailures = launchFailures
        windowModels = workspace.windows.map { WindowModel(id: $0.id, app: self) }
        refreshAttention()
    }
    #endif

    // MARK: Problems

    static let gitMissingMessage = String(localized: "Git isn't installed, so branches, changes, pull requests and new worktrees are unavailable until you install the Xcode Command Line Tools (run xcode-select --install in Terminal).")

    /// Everything that went wrong while starting, as the one message the alert shows. Each problem
    /// is a sentence of its own that says what the user is left without.
    static func startupMessage(for problems: [String]) -> String? {
        switch problems.count {
        case 0: nil
        case 1: problems[0]
        default: String(localized: "Archipel started with \(problems.count) problems:\n\n") + problems.map { "• \($0)" }.joined(separator: "\n\n")
        }
    }

    /// Not in the same turn: the alert is still on its way out, and SwiftUI drops a presentation
    /// asked for while it dismisses.
    private func presentNextProblemSoon() {
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            // Something else may have come up meanwhile; the line moves on when that is dismissed.
            guard let self, self.problem == nil, !self.queuedProblems.isEmpty else { return }
            self.problem = self.queuedProblems.removeFirst()
        }
    }

    /// For anything the user asks for that needs git: a clear message instead of the system's
    /// install dialog.
    func requireGit() throws {
        if !isGitAvailable { throw GitError(message: Self.gitMissingMessage) }
    }

    // MARK: Command line

    /// Turns the `archipel` command on or off for as long as the app runs and for later launches.
    /// Sessions already running keep what they were started with: off, their commands find the
    /// socket gone; on again, the socket is back where they look for it.
    func setCommandLineTool(enabled: Bool) {
        settings.commandLineToolEnabled = enabled
        if enabled {
            if let failure = startControlServer() { problem = failure }
        } else {
            controlServer?.stop()
            ownsControlSocket = false
            stopBoundedControlServer()
        }
    }

    /// Turns the experimental Worktree Boundaries on or off. Like a change of a boundary, it
    /// reaches sessions started afterwards; running ones keep what they were started with.
    func setWorktreeBoundaries(enabled: Bool) {
        settings.worktreeBoundariesEnabled = enabled
        guard settings.commandLineToolEnabled else { return }
        if enabled {
            if let failure = startBoundedControlServer() { problem = failure }
        } else {
            stopBoundedControlServer()
        }
    }

    /// Turns the experimental Remote Machines on or off. Off hangs up everywhere and keeps the list.
    func setRemoteMachines(enabled: Bool) {
        settings.remoteMachinesEnabled = enabled
        guard !enabled else {
            connectMachinesInUse()
            return startWaitingSessions()
        }
        remoteMachines.disconnectAll()
        // Has nothing left to connect to, and takes its own attempt with it.
        for window in windowModels { window.remoteProjectRequest = nil }
    }

    /// Returns nil once the servers listen, else the sentence for the user. The bounded one only
    /// while Worktree Boundaries are on: off, no session is bounded and none is given its socket.
    private func startControlServer() -> String? {
        let server = controlServer ?? makeControlServer(at: Self.controlSocketURL, bounded: false)
        controlServer = server
        var failure: String?
        do {
            try server.start()
            ownsControlSocket = true
        } catch {
            ownsControlSocket = false
            failure = String(localized: "The archipel command couldn't start (\(String(describing: error))), so agents and terminals can't use it to reach Archipel.")
        }
        if settings.worktreeBoundariesEnabled, let boundedFailure = startBoundedControlServer() {
            failure = failure ?? boundedFailure
        }
        return failure
    }

    private func startBoundedControlServer() -> String? {
        let server = boundedControlServer ?? makeControlServer(at: Self.boundedControlSocketURL, bounded: true)
        boundedControlServer = server
        do {
            try server.start()
            ownsBoundedControlSocket = true
            return nil
        } catch {
            ownsBoundedControlSocket = false
            return String(localized: "The archipel command couldn't start for sessions limited to their worktree (\(String(describing: error))), so agents in those sessions can't use it to reach Archipel.")
        }
    }

    private func stopBoundedControlServer() {
        boundedControlServer?.stop()
        ownsBoundedControlSocket = false
    }

    private func makeControlServer(at socketURL: URL, bounded: Bool) -> ControlServer {
        ControlServer(socketURL: socketURL) { [weak self] request in
            guard let self else { return ControlResponse(error: ControlError("Archipel is quitting.")) }
            return await self.respond(to: request, bounded: bounded)
        }
    }

    /// What every session gets so that `archipel` in it reaches this app, and the folder to put in
    /// front of its PATH. Without a socket of its own the app sets the socket variable empty rather
    /// than leaving it out: the command then says the app can't be reached, where it would
    /// otherwise look for its build's usual socket, which can belong to another Archipel, or keep
    /// the socket of the Archipel this one was started from.
    var commandLineSessionEnvironment: (variables: [String: String], pathPrefix: String?) {
        guard ownsControlSocket, let controlServer else { return ([ControlProtocol.socketVariable: ""], nil) }
        let variables = [
            ControlProtocol.socketVariable: controlServer.socketURL.path,
            ControlProtocol.executableVariable: (commandLineLink ?? commandLineExecutableURL).path,
        ]
        // Without the link the folder holds no `archipel`, and the variable is all there is.
        return (variables, commandLineLink?.deletingLastPathComponent().path)
    }

    /// The login shell's PATH, for finding tools such as `gh` that launchd's
    /// bare PATH does not reach.
    func toolSearchPATH() async -> String {
        await loginPATH.value
    }

    // MARK: Windows

    func window(id: WindowPlace.ID) -> WindowModel? {
        windowModels.first { $0.id == id }
    }

    /// The window model of a main window. Nil for Settings, the menu bar panel, sheets and popovers.
    func window(for nsWindow: NSWindow?) -> WindowModel? {
        guard let nsWindow else { return nil }
        return windowModels.first { $0.nsWindow === nsWindow }
    }

    /// The window that the menu bar, notifications and everything else outside a window act on:
    /// the one the user last brought forward or clicked into.
    var activeWindow: WindowModel {
        window(id: activeWindowID) ?? windowModels[0]
    }

    /// Called when a main window becomes key and on every click into one, so it runs often.
    func setActiveWindow(_ id: WindowPlace.ID) {
        // Every write of the workspace re-renders whatever reads it.
        guard id != activeWindowID, workspace.window(id: id) != nil else { return }
        // Not through `mutate`: nothing changes but where mutations act, and nothing on screen
        // depends on that. The next save writes it along.
        workspace.setActiveWindow(id)
        activeWindowID = id
    }

    /// The user closed the window. One of several is forgotten, and a worktree it showed goes to
    /// a window waiting for it. The last one keeps its place, which the next window opens on.
    func closeWindow(_ id: WindowPlace.ID) {
        guard workspace.windows.count > 1, let window = window(id: id) else { return }
        // What would keep the model alive, or call into it once its window is gone.
        window.islandWillSwitch = nil
        window.releasePaneHold()
        if problemWindowID == id {
            problemWindowID = windowModels.first { $0.id != id && $0.isVisible }?.id ?? windowModels.first { $0.id != id }?.id
        }
        if !window.mountedPanes.isEmpty { closingWindows.append(window) }
        changingSelection(in: id) { _ = $0.closeWindow(id) }
    }

    /// The last pane of a window was unmounted.
    func windowDidUnmount(_ window: WindowModel) {
        if closingWindows.contains(where: { $0 === window }) { closingWindows.removeAll { $0 === window } }
    }

    /// Makes a model for every window the workspace gained and drops those of windows it lost. Run
    /// after each mutation, so a model is never made in the middle of a view update.
    private func syncWindowModels() {
        if !windowModels.map(\.id).elementsEqual(workspace.windows.map(\.id)) {
            let kept = Dictionary(windowModels.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            windowModels = workspace.windows.map { kept[$0.id] ?? WindowModel(id: $0.id, app: self) }
        }
        if activeWindowID != workspace.activeWindowID { activeWindowID = workspace.activeWindowID }
    }

    /// The sessions on screen in any window: the selected tab of every pane of every open worktree.
    var sessionIDsOnScreen: Set<Session.ID> {
        Set(workspace.openWorktreeIDs.flatMap { workspace.visibleSessionIDs(in: $0) })
    }

    /// The runs on screen in any window, as `sessionIDsOnScreen`.
    var runIDsOnScreen: Set<UUID> {
        var ids = Set<UUID>()
        for worktreeID in workspace.openWorktreeIDs {
            for pane in workspace.worktree(id: worktreeID)?.panes ?? [] {
                if case .orchestrator(let id)? = pane.selectedTab?.content { ids.insert(id) }
            }
        }
        return ids
    }

    // MARK: Selection

    func select(session id: Session.ID?, in window: WindowPlace.ID) {
        guard let id else { return }
        guard workspace.session(id: id) != nil else {
            // Wherever sessions are listed by what needs the user, a run is listed under its own id.
            if let tab = workspace.tab(showingRun: id) {
                select(tab: tab.id, in: window)
                orchestrator.entry(for: id)?.viewState.followsActiveItem = true
            }
            return
        }
        changingSelection(in: window, keyboard: .wentToTab) { $0.selectSession(id) }
        // Asking for a session by name is engaging with it, even when it was on screen already.
        markViewed(id)
    }

    func select(tab id: Tab.ID, in window: WindowPlace.ID) {
        changingSelection(in: window, keyboard: .wentToTab) { $0.selectTab(id: id) }
        if let viewed = workspace.tab(id: id)?.content.statusID { markViewed(viewed) }
    }

    /// Observed here rather than in a view: the app keeps running, and agents keep working, after
    /// its window was closed, and coming back to it then still has to refresh and resume polling.
    private func observeActivation() {
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appDidBecomeActive() }
        }
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appDidResignActive() }
        }
        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] notification in
            let key = notification.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self, let window = self.window(for: key) else { return }
                self.setActiveWindow(window.id)
            }
        }
    }

    func appDidBecomeActive() {
        guard !isAppActive else { return }
        if let request = dockAttentionRequest {
            NSApp.cancelUserAttentionRequest(request)
            dockAttentionRequest = nil
        }
        isAppActive = true
        terminalApp?.setAppFocused(true)
        liveActivity.appDidBecomeActive()
        playAwaitedPulses()
        // Coming back to the app does not mark anything as seen: the window may have been in front
        // all along with nobody at the desk. Clicking or typing into a session does; see
        // watchSessionInteraction().
        // An editor or an agent may have been installed while the user was away.
        refreshInstalledEditors()
        refreshAgentAvailability()
        Task { await refreshLoginEnvironment() }
        refreshAgentAvailabilityOnMachines()
        if !isGitAvailable { lookForGitAgain() }
        refreshBranches()
        refreshWorktreeDiscovery()
        refreshGitStatus(lookingUpPullRequests: true, minimumPullRequestAge: .seconds(30))
        fetchRemotesIfDue()
        startGitStatusTimer()
        // A folder that was not a repository, or was on a disk that was not mounted, may be one now.
        syncGitWatchers(retryingUnwatchable: true)
    }

    /// Plays the glows that waited for the app to come back, one after the other from the top of
    /// the sidebar down. Started together they would all run in step.
    private func playAwaitedPulses() {
        awaitedPulsesTask?.cancel()
        awaitedPulsesTask = Task { @MainActor [weak self] in
            // The window is still coming to the front, and the start of the glow would be missed.
            try? await Task.sleep(for: .milliseconds(300))
            // The user may have switched away again by now. Then they keep waiting.
            guard let self, isAppActive, !Task.isCancelled else { return }
            // Several worktrees can share a project header or an island button, which then plays
            // once, for whatever needs the user most.
            var order: [PulseTarget] = []
            var pulses: [PulseTarget: StatusPulse] = [:]
            for (id, pulse) in statusRouter.takeAwaitedGlows(in: workspace.allWorktrees, activities: activities) {
                for target in pulseTargets(for: id) {
                    if pulses[target] == nil { order.append(target) }
                    pulses[target] = max(pulses[target] ?? pulse, pulse)
                }
            }
            for target in order {
                guard let pulse = pulses[target] else { continue }
                play(pulse, on: target)
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    /// Where a worktree's glow can be seen right now.
    private enum PulseTarget: Hashable {
        case worktree(Worktree.ID)
        case project(Project.ID)
        case island(Island.ID)
    }

    /// One per window at most: each window may show the worktree a different way.
    private func pulseTargets(for id: Worktree.ID) -> [PulseTarget] {
        var targets: [PulseTarget] = []
        for window in windowModels {
            let target = pulseTarget(for: id, in: window)
            if !targets.contains(target) { targets.append(target) }
        }
        return targets
    }

    private func pulseTarget(for id: Worktree.ID, in window: WindowModel) -> PulseTarget {
        // The "Needs Me" list has rows from every island and ignores what is collapsed.
        guard !window.showsOnlyNeedsMe else { return .worktree(id) }
        if let island = workspace.island(containingWorktree: id), island.id != window.place?.selectedIslandID {
            return .island(island.id)
        }
        if let project = workspace.project(containingWorktree: id), !project.isExpanded {
            return .project(project.id)
        }
        return .worktree(id)
    }

    private func play(_ pulse: StatusPulse, on target: PulseTarget) {
        switch target {
        case .worktree(let id): statusPulses[id, default: StatusPulseCount()].play(pulse)
        case .project(let id): projectPulses[id, default: StatusPulseCount()].play(pulse)
        case .island(let id): islandPulses[id, default: StatusPulseCount()].play(pulse)
        }
    }

    func appDidResignActive() {
        guard isAppActive else { return }
        isAppActive = false
        terminalApp?.setAppFocused(false)
        if !isMainWindowVisible { stopGitStatusTimer() }
    }

    func refreshInstalledEditors() {
        let installed = ExternalEditor.installed(including: settings.externalEditorBundleID)
        if installed != installedEditors { installedEditors = installed }
    }

    /// Looks for each agent's executable once the login PATH is known. A missing agent is otherwise
    /// only found out when a session fails to start. Only on this Mac, where it costs next to nothing.
    func refreshAgentAvailability() {
        agentAvailabilityGeneration += 1
        let generation = agentAvailabilityGeneration
        Task { [weak self] in
            guard let path = await self?.loginPATH.value else { return }
            guard let self else { return }
            let agents = self.agentRegistry.adapters
            let lookups = agents.map { (agent: $0, override: self.settings.executablePath(for: $0.id)) }
            let installed = await Task.detached(priority: .utility) {
                Set(lookups.filter {
                    Self.locateExecutable($0.agent, override: $0.override, inPATH: path).path != nil
                }.map(\.agent.id))
            }.value
            guard generation == self.agentAvailabilityGeneration else { return }
            if installed != self.agentAvailability.onThisMac { self.agentAvailability.onThisMac = installed }
            // Until the user picks one, the default is an agent that can actually start.
            if let first = agents.first(where: {
                $0.capabilities.acceptsPrompts && installed.contains($0.id) && self.settings.isEnabled($0.id)
            }) {
                self.settings.suggestDefaultAgent(first.id)
            }
        }
    }

    /// Asks the login shell again for the PATH and whatever else it exports, when something may have
    /// been installed since the last time, or always with `force`. Running sessions keep what they
    /// started with.
    func refreshLoginEnvironment(force: Bool = false) async {
        if let loginShellRequest {
            await loginShellRequest.value
            // That one may have been asked before the change this is about.
            guard force else { return }
        }
        let profiles = Self.shellProfiles()
        let agents = agentRegistry.adapters.filter(\.capabilities.acceptsPrompts)
        let installed = agents.filter { agentAvailability.onThisMac.contains($0.id) }.count
        let found: LoginShellRefresh.Found = installed == 0 ? .nothing : installed < agents.count ? .some : .everything
        guard force || loginShellRefresh.isDue(found: found, profiles: profiles) else { return }
        loginShellRefresh.asked(profiles: profiles)
        let request = Task {
            let hasChanged = await LoginEnvironment.askAgain()
            // Starting a shell can write to its files, fish's variables for one, which is no news.
            loginShellRefresh.asked(profiles: Self.shellProfiles())
            guard hasChanged else { return }
            let path = Task.detached { await LoginEnvironment.resolvePATH() }
            loginPATH = path
            GitClient.resolveSearchPATH { await path.value }
            refreshAgentAvailability()
        }
        loginShellRequest = request
        await request.value
        if loginShellRequest == request { loginShellRequest = nil }
    }

    /// For the status timer: while the app stays in front, only a changed startup file is reason
    /// enough to run them all.
    func refreshLoginEnvironmentIfProfilesChanged() {
        guard loginShellRequest == nil, loginShellRefresh.hasChanged(Self.shellProfiles()) else { return }
        Task { await refreshLoginEnvironment() }
    }

    private static func shellProfiles() -> [String: Date] {
        LoginShellRefresh.profiles(home: FileManager.default.homeDirectoryForCurrentUser, environment: ProcessInfo.processInfo.environment)
    }

    /// The PATH, after a login shell that is being asked right now has answered.
    func latestLoginPATH() async -> String {
        await loginShellRequest?.value
        return await loginPATH.value
    }

    /// Try Again on a session that could not start: the missing tool may have been installed into a
    /// folder only a new shell has on its PATH. The pane shows progress meanwhile, as for any start.
    func startAgain(_ id: Session.ID) async {
        launchFailures[id] = nil
        let launch = launchGenerations[id]
        await refreshLoginEnvironment(force: true)
        // Closed, or started by other means in the meantime.
        guard workspace.session(id: id) != nil, launchGenerations[id] == launch else { return }
        restartSessionNow(id)
    }

    /// `machine` is where the agent would run, nil for this Mac.
    func isInstalled(_ agent: any AgentAdapter, on machine: UUID? = nil) -> Bool {
        agentAvailability.has(agent.id, on: home(of: agent, workingOn: machine))
    }

    /// The tools may have been installed since the launch said they were missing.
    private func lookForGitAgain() {
        Task { [weak self] in
            let found = await Task.detached(priority: .utility) { DeveloperTools.isGitInstalled() }.value
            guard found, let self, !self.isGitAvailable else { return }
            self.isGitAvailable = true
            self.refreshBranches()
            self.refreshWorktreeDiscovery()
            self.refreshGitStatus(lookingUpPullRequests: true)
            self.syncGitWatchers(retryingUnwatchable: true)
            self.loadProjectIcons()
        }
    }

    /// Every mutation that can change which session is on screen goes through
    /// here, so the terminal that left the screen stops rendering and the one
    /// that entered it is started and marked as seen.
    ///
    /// - Parameter window: The window the change acts in, nil for the active one. A removal can move
    ///   other windows too, so what is on screen is compared across all of them.
    /// - Parameter keyboard: Why the keyboard might follow to the tab that is in front afterwards.
    func changingSelection(in window: WindowPlace.ID? = nil, keyboard: KeyboardMove = .tabChanged, _ change: (inout Workspace) -> Void) {
        let target = window.flatMap { workspace.window(id: $0)?.id } ?? workspace.activeWindowID
        let before = workspace
        // Tried on a copy first, to know where the change leads before it is made.
        var next = workspace
        next.inWindow(target, change)
        let moved = Set(windowModels.lazy.map(\.id).filter { Self.placeChanged(of: $0, from: before, to: next) })
        for window in windowModels where window.id == target || moved.contains(window.id) { window.releasePaneHold() }
        let previous = sessionIDsOnScreen
        let previousRuns = runIDsOnScreen
        let previousTabs = Dictionary(windowModels.map { ($0.id, $0.focusedTab?.id) }, uniquingKeysWith: { first, _ in first })
        for window in windowModels where moved.contains(window.id) {
            let old = before.window(id: window.id)?.selectedIslandID
            let new = next.window(id: window.id)?.selectedIslandID
            if old != new { window.islandWillSwitch?(old, new) }
        }
        let handover = handover(from: before, to: next)
        mutate { $0.inWindow(target, change) }
        if let handover { complete(handover) }
        for window in windowModels {
            if window.id == target || moved.contains(window.id) {
                window.selectionChanged(from: before.window(id: window.id)?.selectedWorktreeID, placeMoved: moved.contains(window.id))
            } else {
                window.pruneSidebarSelection()
            }
        }
        if windowModels.contains(where: { before.window(id: $0.id)?.selectedWorktreeID != workspace.window(id: $0.id)?.selectedWorktreeID }) {
            SidebarTips.worktreeSwitched()
        }
        if !moved.isEmpty { refreshGitStatus(lookingUpPullRequests: true) }
        let current = sessionIDsOnScreen
        for id in previous.subtracting(current) {
            terminals[id]?.setOccluded(true)
            signIns[id]?.terminal.setOccluded(true)
        }
        for id in current {
            ensureRunning(id)
            terminals[id]?.setOccluded(false)
            signIns[id]?.terminal.setOccluded(false)
        }
        openVisibleWebPages()
        // Only what came on screen. A session that merely stayed visible while the selection moved
        // elsewhere (the other pane of a split, say) was not looked at because of it.
        for id in current.subtracting(previous) { markViewed(id) }
        for id in runIDsOnScreen.subtracting(previousRuns) { markViewed(id) }
        // Once the sessions are running, so there is something to hand the keyboard to.
        for window in windowModels {
            let before = previousTabs[window.id] ?? nil
            let move = window.id == target ? keyboard : .tabChanged
            if move == .wentToTab || window.focusedTab?.id != before { window.moveKeyboard(move, from: before) }
        }
    }

    /// Whether the window's island or selected worktree differs between the two.
    private static func placeChanged(of id: WindowPlace.ID, from before: Workspace, to after: Workspace) -> Bool {
        let old = before.window(id: id)
        let new = after.window(id: id)
        return old?.selectedIslandID != new?.selectedIslandID || old?.selectedWorktreeID != new?.selectedWorktreeID
    }

    /// Creates the page of every web tab on screen, so its view finds the page already there. Making
    /// it in the view's body would change observed state in the middle of a view update.
    private func openVisibleWebPages() {
        for pane in workspace.openWorktreeIDs.flatMap({ workspace.worktree(id: $0)?.panes ?? [] }) {
            if let tab = pane.selectedTab, case .web(let url) = tab.content { openWebPage(url, in: tab.id) }
        }
    }

    private func markViewed(_ id: Session.ID) {
        // Without hooks nothing tells us that the user dealt with a request,
        // so looking at the session has to count as dealing with it.
        if hasUnreportedRequest(id), let before = activities[id] {
            var activity = before
            activity.status = .finished
            store(activity, replacing: before, of: id)
            sessionStatusChanged(id, from: before.status, to: .finished)
        }
        clearUnread(id)
    }

    /// A request from an agent that will not say when it was answered.
    private func hasUnreportedRequest(_ id: Session.ID) -> Bool {
        activities[id]?.needsUser == true
            && effectiveAgent(for: id)?.reportsLifecycleThroughHooks == false
    }

    private func clearUnread(_ id: Session.ID) {
        // Observers fire on every write, equal or not, and this runs on every selection change.
        if activities[id]?.unread == true { activities[id]?.markViewed() }
        statusRouter.seen(id)
        notifier.clear(sessionID: id)
    }

    func hasUnread(in worktree: Worktree) -> Bool {
        worktree.attentionIDs.contains { activities[$0]?.unread == true }
    }

    /// Clears the unread state of a worktree's sessions without opening them. Pending requests
    /// are left alone, since nobody looked at the session to answer them.
    func markRead(worktree id: Worktree.ID) {
        for id in workspace.worktree(id: id)?.attentionIDs ?? [] { clearUnread(id) }
    }

    func isBeingViewed(_ id: Session.ID) -> Bool {
        // Archipel can be active with only Settings in front and its windows closed or in the Dock.
        guard NSApp.isActive else { return false }
        return windowModels.contains { $0.isInSight(id) }
    }

    // MARK: Islands

    func addIsland(name: String, symbol: String, tint: Tint, boundary: Boundary = .fullAccess) {
        changingSelection { workspace in
            let id = workspace.addIsland(name: name, symbol: symbol, tint: tint)
            workspace.updateIsland(id: id) { $0.boundary = boundary }
        }
    }

    func removeIsland(_ id: Island.ID) {
        let removal = workspace.removal(ofIsland: id)
        let projects = removal?.island.projects ?? []
        let comments = reviewComments(of: projects)
        var removed = false
        changingSelection { removed = $0.removeIsland(id: id) }
        guard removed, let removal else { return }
        projects.forEach(forgetRelay)
        registerRestore(removal, comments: comments)
    }

    // MARK: Projects

    /// One at a time, so two picked worktrees of the same repository end up in one project
    /// instead of racing to create it twice.
    ///
    /// - Parameter island: Where new projects go. Nil means the island the window shows when each
    ///   one is inserted, which the git lookups before that leave time to change.
    /// - Parameter window: Where the added projects are selected, nil for the active window. Taken
    ///   now, since the user may be in another window by the time git has answered.
    func addProjects(folders: [URL], to island: Island.ID? = nil, in window: WindowPlace.ID? = nil) {
        let window = window ?? activeWindowID
        Task {
            for folder in folders { await addProject(folder: folder, to: island, in: window) }
            refreshBranches()
            refreshWorktreeDiscovery()
        }
    }

    /// Like VS Code, a picked linked worktree is treated as part of its repository: the main
    /// checkout becomes the project (and its locked primary), and the picked folder joins it as a
    /// worktree. Plain folders and main checkouts become projects as they are.
    private func addProject(folder: URL, to island: Island.ID?, in window: WindowPlace.ID) async {
        var folder = folder
        if let place = RemotePath(folder) {
            // git lists worktrees with symlinks resolved, and only the machine can do that.
            do {
                folder = try await RemoteFolderListing.resolve(place.absolutePath, on: place.machine)
            } catch {
                problem = String(localized: "\(folder.lastPathComponent) couldn't be added. \(error.localizedDescription)")
                return
            }
        }
        if let tracked = project(atFolder: folder), let main = tracked.worktrees.first(where: \.isMain) {
            changingSelection(in: window, keyboard: .wentToTab) { $0.selectWorktree(main.id) }
            return
        }
        // A second project for the same repository would come back beside the first one, with
        // none of its sessions, once the island is restored.
        if let archived = archivedIsland(holding: folder) {
            reportArchivedFolder(folder, in: archived)
            return
        }
        if let main = await mainCheckout(ofLinkedWorktree: folder) {
            if let archived = archivedIsland(holding: main) {
                reportArchivedFolder(folder, in: archived)
                return
            }
            let worktree = Worktree(path: folder, branch: await git.currentBranch(in: folder))
            if let existing = project(atFolder: main) {
                // Compared with symlinks followed, before adding: `addWorktree` only tells spellings
                // apart, and the same folder picked through a symlink would become a second worktree.
                let key = Self.resolvedKey(folder)
                let tracked = existing.worktrees.first { Self.resolvedKey($0.path) == key }
                // Left half archived. A second row for its folder would keep it from being restored.
                if tracked == nil, let archived = existing.archivedWorktrees.first(where: { Self.resolvedKey($0.worktree.path) == key }) {
                    problem = String(localized: "\(folder.abbreviatedPath) belongs to the archived worktree \(archived.worktree.displayName). Restore it from the archive to get it back.")
                    return
                }
                changingSelection(in: window, keyboard: .wentToTab) {
                    $0.updateProject(id: existing.id) { $0.isExpanded = true }
                    if let tracked {
                        $0.selectWorktree(tracked.id)
                    } else {
                        $0.addWorktree(worktree, to: existing.id)
                    }
                }
                return
            }
            let project = insertProject(folder: main, to: island, in: window)
            changingSelection(in: window, keyboard: .wentToTab) { _ = $0.addWorktree(worktree, to: project.id) }
            return
        }
        insertProject(folder: folder, to: island, in: window)
    }

    private func project(atFolder folder: URL) -> Project? {
        // Resolved because git hands back the main checkout with symlinks followed.
        let key = Self.resolvedKey(folder)
        return workspace.islands.flatMap(\.projects).first { Self.resolvedKey($0.folderURL) == key }
    }

    @discardableResult
    private func insertProject(folder: URL, to islandID: Island.ID?, in window: WindowPlace.ID) -> Project {
        let main = Worktree(path: folder, isMain: true)
        // The root folder of a machine has no name of its own.
        let machine = folder.pathOnItsMachine == "/" ? folder.machineID.flatMap(remoteMachines.machine) : nil
        let project = Project(name: machine?.name ?? folder.lastPathComponent, folderURL: folder, worktrees: [main])
        // An island deleted while git was asked falls back to the one the window shows, and a window
        // closed meanwhile to the active one's.
        let shown = (self.window(id: window) ?? activeWindow).selectedIsland
        guard let island = islandID.flatMap({ workspace.island(id: $0) }) ?? shown else { return project }
        changingSelection(in: window, keyboard: .wentToTab) {
            _ = $0.addProject(project, to: island.id)
            $0.selectWorktree(main.id)
        }
        loadIcon(of: project)
        return project
    }

    /// The main checkout when `folder` is the root of a linked worktree; nil for main checkouts,
    /// subfolders, bare repositories and plain folders.
    private func mainCheckout(ofLinkedWorktree folder: URL) async -> URL? {
        guard isGitAvailable, let entries = try? await git.worktrees(of: folder),
              let main = entries.first, main.isMain,
              entries.dropFirst().contains(where: { Self.resolvedKey($0.path) == Self.resolvedKey(folder) }),
              await git.isRepository(main.path)
        else { return nil }
        return main.path
    }

    func setProject(_ id: Project.ID, expanded: Bool) {
        mutate { $0.updateProject(id: id) { $0.isExpanded = expanded } }
        // Collapsed projects are left out of the status poll, so the rows coming into view are stale.
        if expanded, let project = workspace.project(id: id) {
            refreshGitStatus(of: project.worktrees.map(\.id), lookingUpPullRequests: true)
        }
    }

    func removeProject(_ project: Project) {
        guard let removal = workspace.removal(ofProject: project.id) else { return }
        let comments = reviewComments(of: [removal.project])
        changingSelection { $0.removeProject(id: project.id) }
        forgetRelay(of: project)
        registerRestore(removal, comments: comments)
    }

    /// Switches `window`, nil for the active one, to the destination island too, so the project
    /// doesn't just vanish from the sidebar. Every window that shows a worktree of it goes along.
    func moveProject(_ id: Project.ID, to island: Island.ID, in window: WindowPlace.ID? = nil) {
        let before = workspace.placement(ofProject: id)
        guard before?.islandID != island else { return }
        changingSelection(in: window) { $0.moveProjectWithWindows(id: id, to: island) }
        registerMove(ofProject: id, from: before)
    }

    // MARK: Worktrees

    /// Git worktrees of the project that are not in the sidebar yet, dismissed ones included.
    /// Prunable ones are left out: their folder is gone, so there is nothing to open.
    func availableWorktrees(for project: Project) async throws -> [GitWorktreeEntry] {
        try requireGit()
        let entries = try await git.worktrees(of: project.folderURL)
        let current = workspace.project(id: project.id) ?? project
        let aligned = Self.aligned(entries, to: current)
        gitWorktrees[project.id] = aligned
        return Self.untracked(aligned ?? Self.withoutBareRepository(entries), in: current)
    }

    /// The branches that are really checked out somewhere, which git refuses to check out a second
    /// time. A worktree whose folder was deleted does not count: `createWorktree` and `switchBranch`
    /// drop the leftover registration before they use its branch. One that is merely out of reach
    /// keeps its branch, see `isLeftover`.
    func checkedOutBranches(of project: Project) async throws -> Set<String> {
        try requireGit()
        return Set(try await git.worktrees(of: project.folderURL).lazy.filter { !Self.isLeftover($0) }.compactMap(\.branch))
    }

    /// Whether git's registration of a worktree is all that is left of it. git says prunable for
    /// any folder it cannot find, which includes every worktree on a volume that is not mounted,
    /// and those must keep their registration and their branch. Touches the disk.
    static func isLeftover(_ entry: GitWorktreeEntry) -> Bool {
        // The machine a worktree is on has looked for the folder itself.
        entry.isPrunable && (entry.path.isRemote || isDeletedWorktree(entry.path))
    }

    /// Whether a worktree's folder was deleted, as far as can be told: it is missing from a place
    /// that is still there, and was not just renamed beside where it used to be. Touches the disk.
    static func isDeletedWorktree(_ path: URL) -> Bool {
        WorktreeLocation.isProvablyGone(path) && WorktreeLocation.movedWorktree(from: path) == nil
    }

    /// Worktrees git still lists although their folder is gone, as of the last refresh.
    func prunableWorktrees(of project: Project.ID) -> [GitWorktreeEntry] {
        (gitWorktrees[project] ?? []).filter(\.isPrunable)
    }

    /// Drops git's registration of a worktree whose folder was deleted, if `branch` is held by one,
    /// so the branch can be checked out again. Does nothing for a branch in a worktree that exists.
    ///
    /// Throws when the worktree holding the branch cannot be reached right now, most likely because
    /// its volume is not mounted. Its registration stays, so git would refuse the branch anyway;
    /// this only says why in words that point at the disk.
    ///
    /// Throws `LeftoverWorktreeError` unless `confirmed`. A folder that was moved somewhere else
    /// looks exactly like a deleted one, and dropping its registration takes its index and HEAD
    /// with it, so that is only done once the user has said the folder is really gone.
    func releasePrunedBranch(_ branch: String, in project: Project, confirmed: Bool) async throws {
        guard isGitAvailable, let entries = try? await git.worktrees(of: project.folderURL) else { return }
        for entry in entries where entry.isPrunable && entry.branch == branch {
            if let moved = WorktreeLocation.movedWorktree(from: entry.path) {
                throw GitError(message: String(localized: "The branch \(branch) is checked out in a worktree that was moved from \(entry.path.abbreviatedPath) to \(moved.abbreviatedPath). Run \"git worktree repair\" in that folder so git finds it again, then add it from Add Worktree."))
            }
            guard entry.path.isRemote || WorktreeLocation.isProvablyGone(entry.path) else {
                throw GitError(message: String(localized: "The branch \(branch) is checked out in the worktree at \(entry.path.abbreviatedPath), which can't be reached right now. If it is on an external or network volume, connect that and try again."))
            }
            guard confirmed else { throw LeftoverWorktreeError(branch: branch, path: entry.path.abbreviatedPath) }
            try? await git.removeWorktree(repository: project.folderURL, path: entry.path)
        }
    }

    /// A branch is held by a worktree whose folder is missing, and using it elsewhere means
    /// dropping that worktree for good. The sheets ask before they try again.
    struct LeftoverWorktreeError: LocalizedError, Equatable {
        var branch: String
        /// The missing folder, already shortened for showing.
        var path: String

        var errorDescription: String? {
            String(localized: "The branch \(branch) is checked out in a worktree at \(path), whose folder is missing.")
        }

        /// What the confirmation says. Shared so both sheets put the choice the same way.
        var question: String {
            String(localized: "git still has \(branch) checked out in a worktree at \(path), and that folder is missing. If you deleted it, release the branch to use it here.\n\nIf you moved or renamed the folder, cancel instead. Releasing the branch would leave the moved worktree broken. Run \"git worktree repair\" inside it so git finds it again.")
        }
    }

    /// Archived worktrees count as known. If the folder of one still exists, archiving was
    /// interrupted, and it has to be restored from the archive instead of added again.
    static func untracked(_ entries: [GitWorktreeEntry], in project: Project) -> [GitWorktreeEntry] {
        let known = Set((project.worktrees + project.archivedWorktrees.map(\.worktree)).map { Project.worktreeKey($0.path) })
        return entries.filter { !$0.isPrunable && !known.contains(Project.worktreeKey($0.path)) }
    }

    /// Worktrees are created outside the repository by default so they never
    /// show up as untracked files inside it.
    /// The task running this can be cancelled until git starts adding the worktree; after that the
    /// worktree exists and is shown.
    ///
    /// `window` is where the new worktree is selected, nil for the active window. The creations all
    /// take it before git starts, since the user may be in another window by the time it is done.
    ///
    /// With `select` false the new worktree joins the sidebar without being opened, and its setup
    /// script runs in the background; for the `archipel` command, whose user may be looking at
    /// something else entirely.
    @discardableResult
    func createWorktree(in project: Project, branch: String, createBranch: Bool, releasingLeftover: Bool = false, window: WindowPlace.ID? = nil, select: Bool = true) async throws -> WorktreeCreation {
        let window = window ?? activeWindowID
        return try await createWorktree(in: project, branch: branch, from: createBranch ? .newBranch : .existingBranch(releasingLeftover: releasingLeftover), window: window, select: select)
    }

    /// A worktree for a branch that so far only exists on a remote, given as `origin/feature`. It
    /// gets a local branch of the same name that tracks the remote one, the way `git switch feature`
    /// would set it up.
    @discardableResult
    func createWorktree(in project: Project, tracking remoteBranch: String, window: WindowPlace.ID? = nil, select: Bool = true) async throws -> WorktreeCreation {
        let window = window ?? activeWindowID
        try requireGit()
        guard let tracking = await git.remoteTrackingBranch(remoteBranch, in: project.folderURL) else {
            throw GitError(message: String(localized: "\(remoteBranch) isn't a remote branch any more, or a local branch has taken its name."))
        }
        return try await createWorktree(in: project, branch: tracking.branch, from: .remoteBranch(tracking.remote), window: window, select: select)
    }

    /// A worktree on a branch with a generated two-word name, for starting work before knowing what
    /// to call it. The folder is the bare words (`quiet-harbor`) and the branch gets the configured
    /// prefix. Publish asks for the real name while the branch still has this one.
    @discardableResult
    func createPlaceholderWorktree(in project: Project, fetchDeadline: Duration? = nil, window: WindowPlace.ID? = nil, select: Bool = true) async throws -> WorktreeCreation {
        let window = window ?? activeWindowID
        try requireGit()
        let project = workspace.project(id: project.id) ?? project
        let isTaken = try await newWorktreeNameCheck(in: project)
        let parent = worktreesFolder(for: project)
        var generator = SystemRandomNumberGenerator()
        let words = PlaceholderName.unused(using: &generator) { words in
            guard let branch = newBranchName(fromTyped: words) else { return true }
            return isTaken(branch, parent.appending(path: words, directoryHint: .isDirectory))
        }
        guard let branch = newBranchName(fromTyped: words) else { throw GitError(message: String(localized: "No name could be generated for the branch.")) }
        return try await createWorktree(in: project, branch: branch, from: .newBranch, folderName: words, placeholder: true, fetchDeadline: fetchDeadline, window: window, select: select)
    }

    /// New Worktree from the menu bar, the palette and the project header: no sheet, so anything
    /// that goes wrong is reported through `problem`. A second one for the same project is ignored
    /// until the first is done, since the two would race for the same free name.
    func startPlaceholderWorktree(in project: Project, window: WindowPlace.ID? = nil) {
        guard !placeholderCreations.contains(project.id) else { return }
        placeholderCreations.insert(project.id)
        let window = window ?? activeWindowID
        Task {
            defer { placeholderCreations.remove(project.id) }
            // The sheet explains and offers to create a repository. If git gives no answer, creating
            // the worktree below fails with the reason.
            if isGitAvailable, (try? await git.repositoryKind(of: project.folderURL)) == GitClient.RepositoryKind.none {
                if let window = self.window(id: window) ?? windowModels.first, window.readyForSheet() { window.addWorktreeProjectID = project.id }
                return
            }
            do {
                // Without a sheet there is nobody to tell that the base could not be fetched, and
                // nothing to press Cancel on, so the fetch gets the switch's deadline and a stale
                // base is accepted silently.
                try await createPlaceholderWorktree(in: project, fetchDeadline: Self.switchFetchDeadline, window: window)
            } catch is CancellationError {
                // The project was removed while git worked.
            } catch {
                problem = String(localized: "The worktree couldn't be created. \(error.localizedDescription)")
            }
        }
    }

    /// Makes a plain folder a repository and shows its files in Changes, where the first commit is made:
    /// a worktree starts from a commit, and without one it would come out empty.
    func createRepository(in project: Project, window: WindowModel) async throws {
        try requireGit()
        try await git.createRepository(in: project.folderURL)
        refreshBranches()
        refreshWorktreeDiscovery()
        refreshGitStatus(lookingUpPullRequests: false)
        syncGitWatchers(retryingUnwatchable: true)
        if let main = workspace.project(id: project.id)?.worktrees.first(where: \.isMain) { window.select(worktree: main.id) }
        window.revealInspector(.changes)
    }

    /// Every name a new branch could collide with: local branches, and remote ones without their
    /// remote, so a generated or typed name never shadows a branch someone already pushed.
    func takenBranchNames(in project: Project) async throws -> Set<String> {
        try requireGit()
        var names = Set(try await git.localBranches(in: project.folderURL))
        // Longest remote first: a remote's own name may contain a slash.
        let remotes = await git.remoteNames(in: project.folderURL).sorted { $0.count > $1.count }
        for branch in try await git.remoteBranches(in: project.folderURL) {
            guard let remote = remotes.first(where: { branch.hasPrefix($0 + "/") }) else { continue }
            names.insert(String(branch.dropFirst(remote.count + 1)))
        }
        return names
    }

    private enum WorktreeSource {
        /// `releasingLeftover` is the user's word that a missing worktree holding the branch was deleted.
        case existingBranch(releasingLeftover: Bool)
        /// Off the project's base.
        case newBranch
        /// A new local branch tracking the branch of the same name on this remote.
        case remoteBranch(String)
    }

    /// `folderName` overrides the folder `worktreePath(for:branch:)` would derive from the branch,
    /// which slugs the whole name, prefix included. `placeholder` marks the branch as one the app
    /// made up, for Publish to ask for a real name first. `fetchDeadline` bounds the base fetch.
    private func createWorktree(
        in project: Project,
        branch: String,
        from source: WorktreeSource,
        folderName: String? = nil,
        placeholder: Bool = false,
        fetchDeadline: Duration? = nil,
        window: WindowPlace.ID,
        select: Bool
    ) async throws -> WorktreeCreation {
        try requireGit()
        // The sheet may have been open while the settings changed.
        let project = workspace.project(id: project.id) ?? project
        let path = folderName.map { worktreesFolder(for: project).appending(path: $0, directoryHint: .isDirectory) }
            ?? worktreePath(for: project, branch: branch)
        if let place = RemotePath(project.folderURL), remoteMachines.homes[place.machine] == nil { throw RemoteCommandError.notConnected }
        // git creates the new branch before it notices the folder is taken, leaving the branch behind
        // after a failed add, so the folder is checked first.
        let isTaken = path.isRemote
            ? try await !RemoteFolderListing.existing([path]).isEmpty
            : FileManager.default.fileExists(atPath: path.path)
        if isTaken {
            throw GitError(message: String(localized: "The folder \(path.abbreviatedPath) already exists. Pick another branch name, or move or delete that folder."))
        }
        // Its folder is gone, but restoring it recreates the folder right there.
        if let archived = archivedWorktree(atPath: path) {
            throw GitError(message: String(localized: "The archived worktree \(archived.displayName) is kept for \(path.abbreviatedPath). Restore it from the archive, or pick another branch name."))
        }
        var start: (name: String, fetchFailure: String?)?
        switch source {
        case .existingBranch(let releasingLeftover):
            // A worktree whose folder was deleted by hand still holds its branch as far as git is concerned.
            try await releasePrunedBranch(branch, in: project, confirmed: releasingLeftover)
        case .newBranch:
            start = await fetchedWorktreeBase(for: project, deadline: fetchDeadline)
        case .remoteBranch(let remote):
            // What is known of a remote branch is as old as the last fetch, and the worktree should
            // start where the branch is now.
            start = ("\(remote)/\(branch)", await fetchFailure(of: (remote, branch), in: project))
        }
        // The fetch is the slow part, and where a user gives up. Nothing has been created yet.
        try Task.checkCancellation()
        if !path.isRemote {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        switch source {
        case .existingBranch:
            try await git.addWorktree(repository: project.folderURL, path: path, branch: branch, createBranch: false)
        case .newBranch:
            try await git.addWorktree(repository: project.folderURL, path: path, branch: branch, createBranch: true, base: start?.name)
        case .remoteBranch:
            try await git.addWorktree(repository: project.folderURL, path: path, branch: branch, tracking: start?.name ?? branch)
        }
        // The project can have been removed while git worked. The folder is then left as it is,
        // like any other worktree of a repository that is not in the sidebar.
        guard workspace.project(id: project.id) != nil else { throw CancellationError() }
        let worktree = Worktree(path: path, branch: branch, placeholderBranch: placeholder ? branch : nil)
        if select {
            changingSelection(in: window, keyboard: .wentToTab) { _ = $0.addWorktree(worktree, to: project.id) }
        } else {
            // Nothing on screen changes, so none of what a change of selection brings applies.
            mutate { _ = $0.addWorktree(worktree, to: project.id, select: false) }
            // The selected worktree's status is refreshed with the selection; this one has none
            // until the next poll otherwise.
            refreshGitStatus(of: [worktree.id], lookingUpPullRequests: false)
        }
        if workspace.project(id: project.id)?.scripts.setupCommand != nil {
            startScript(.setup, in: worktree.id, select: select)
        }
        return WorktreeCreation(worktreeID: worktree.id, baseFetchFailure: start?.fetchFailure)
    }

    struct WorktreeCreation {
        var worktreeID: Worktree.ID
        /// Git's explanation when the base branch, or the remote branch the worktree tracks, could
        /// not be fetched first. The worktree was still created, from that branch as it was last
        /// fetched, which the user should be told.
        var baseFetchFailure: String?
    }

    /// Where a new worktree's branch starts: the project's base branch, else the remote's default
    /// branch. Worktrees are usually fresh tasks, so they should start from what's merged. Nil means
    /// HEAD, for repositories without a remote.
    func worktreeBase(for project: Project) async -> String? {
        if let configured = project.baseBranch { return configured }
        guard isGitAvailable else { return nil }
        return await git.remoteDefaultBranch(in: project.folderURL)
    }

    /// `worktreeBase`, fetched first when it is a remote-tracking branch. A failed fetch (offline,
    /// expired credentials) does not stop the worktree, since a slightly stale base is better than
    /// none, but it is handed back so the user can be told.
    private func fetchedWorktreeBase(for project: Project, deadline: Duration? = nil) async -> (name: String, fetchFailure: String?)? {
        guard let base = await worktreeBase(for: project) else { return nil }
        guard let tracking = await git.remoteTrackingBranch(base, in: project.folderURL) else { return (base, nil) }
        return (base, await fetchFailure(of: tracking, in: project, deadline: deadline))
    }

    private func fetchFailure(of tracking: (remote: String, branch: String), in project: Project, deadline: Duration? = nil) async -> String? {
        do {
            if let deadline {
                try await git.fetch(branch: tracking.branch, from: tracking.remote, in: project.folderURL, timeout: deadline)
            } else {
                try await git.fetch(branch: tracking.branch, from: tracking.remote, in: project.folderURL)
            }
            return nil
        } catch GitRelayError.addressNotApproved where project.folderURL.isRemote {
            // The first push or pull asks about it. Until then a worktree starts from what is there.
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Takes the worktree out of the sidebar. With `deleteFolder` git removes the folder too,
    /// forcing past uncommitted changes when `force` is set and past submodules with
    /// `includingSubmodules` (the sheet only sets them after warning about either). A folder that is
    /// missing only because its volume is not mounted is left registered with git, so the worktree
    /// works again once the volume is back. `deleteBranch` names the branch the user agreed to
    /// delete; it is deleted only if the worktree still had it checked out, and git keeps it when
    /// unmerged, unless it is still at the head of its merged pull request.
    /// Throws when the folder can't be removed, with the worktree still or again in the sidebar. A
    /// branch that cannot be deleted does not throw: the worktree is gone by then, so it is
    /// reported instead.
    /// `window` is the one it is asked for in, nil for the active window, and the one that can undo it.
    func removeWorktree(_ id: Worktree.ID, in window: WindowPlace.ID? = nil, deleteFolder: Bool, deleteBranch: String?, force: Bool, includingSubmodules: Bool = false) async throws -> BranchRemoval {
        guard let worktree = workspace.worktree(id: id), !worktree.isMain,
              let project = workspace.project(containingWorktree: id)
        else { return .notRequested }
        let window = window ?? activeWindowID
        let folderExists: Bool
        let isGone: Bool
        if worktree.path.isRemote {
            // Only asked when it matters. A row can leave the sidebar without a connection, but a folder
            // must not count as deleted because nobody could be asked.
            let parent = worktree.path.deletingLastPathComponent()
            let there = deleteFolder ? try await RemoteFolderListing.existing([worktree.path, parent]) : [worktree.path]
            folderExists = there.contains(worktree.path)
            // Without the folder that held it, it is more likely on a disk that isn't mounted there. As
            // below, its record has to stay then.
            isGone = !folderExists && there.contains(parent)
        } else {
            folderExists = FileManager.default.fileExists(atPath: worktree.path.path(percentEncoded: false))
            // Missing is not the same as deleted: on an unmounted volume the worktree is all still there.
            isGone = !folderExists && Self.isDeletedWorktree(worktree.path)
        }
        if deleteFolder, folderExists { try requireGit() }
        // Found before the folder goes, while a file opened through another spelling of its path
        // (`/private/var` for `/var`, say) can still be resolved to this worktree.
        let resolvedRoot = Self.resolvedKey(worktree.path) + "/"
        let unsavedInside = documents.dirtyURLs.filter { Self.resolvedKey($0).hasPrefix(resolvedRoot) }
        // Read before the removal, which drops the worktree's git state. Only an answer for the
        // very branch the user confirmed counts.
        let mergedHead = gitState(for: id)?.pullRequestLookup.flatMap { lookup in
            lookup.branch == deleteBranch && lookup.pullRequest?.state == .merged ? lookup.pullRequest?.headCommit : nil
        }
        var checkedOut: String?
        if deleteFolder, deleteBranch != nil, isGitAvailable {
            checkedOut = if folderExists {
                // Asked fresh because the cached name lags behind checkouts made in the terminal.
                await git.currentBranch(in: worktree.path)
            } else {
                // Nothing to ask in a folder that is gone; git's own record of the worktree knows.
                await registeredBranch(ofWorktreeAt: worktree.path, in: project)
            }
        }
        // Both before the sessions end, which takes the worktree out of the sidebar when its folder
        // is deleted.
        var removal = workspace.removal(ofWorktree: id)
        // The status poll drops comments of worktrees that are gone; undo has to bring them back.
        let comments = reviewComments.comments(in: worktree.path)
        if isGone || (deleteFolder && !folderExists) { await suspendRuns(in: worktree) }
        if isGone {
            // git still lists the worktree, and its branch counts as checked out there, so it could
            // not be used anywhere else. Asked whatever `deleteFolder` says, since there is no folder
            // left to keep. Failing only means there was no such record.
            if isGitAvailable { try? await git.removeWorktree(repository: project.folderURL, path: worktree.path) }
        } else if deleteFolder, folderExists {
            // git deletes the files one by one. A status read in the middle of that lists the
            // ones already gone as deleted, and the sheet and Changes tab would show them.
            let state = gitState(for: id)
            let key = Project.worktreeKey(worktree.path)
            // The window that showed it, as the removal left it.
            var left: WindowPlace?
            defer { removingWorktreePaths.remove(key) }
            try await git.removeWorktree(
                repository: project.folderURL, path: worktree.path, force: force, includingSubmodules: includingSubmodules,
                endSessions: {
                    await suspendRuns(in: worktree)
                    removal = workspace.removal(ofWorktree: id)
                    state?.holdReads()
                    removingWorktreePaths.insert(key)
                    let shownIn = workspace.window(holding: id)?.id
                    await endSessions(of: workspace.worktree(id: id) ?? worktree) {
                        changingSelection { $0.removeWorktree(id: id) }
                        left = shownIn.flatMap { workspace.window(id: $0) }
                    }
                },
                putBack: {
                    state?.releaseReads()
                    guard let removal else { return }
                    mutate { $0.restore(removal, select: false) }
                    select(worktree: id, ifStillAt: left)
                    for comment in comments { reviewComments.add(comment, in: worktree.path) }
                    refreshBranches()
                    refreshWorktreeDiscovery()
                    refreshGitStatus(of: [id], lookingUpPullRequests: false)
                }
            )
        }
        if isGone || deleteFolder { await removeSnapshots(ofRuns: worktree.orchestratorRunIDs, in: project.folderURL) }
        // Edits to files that no longer exist cannot be saved anywhere. Kept, they would make every
        // Save All fail and hold up quitting with a prompt nothing can satisfy. Forgotten rather
        // than closed, because a file opened under two paths (`CLAUDE.md` linking to `AGENTS.md`)
        // would keep its buffer for the second one.
        if isGone || (deleteFolder && folderExists) {
            for url in unsavedInside.union(unsavedDocuments(under: worktree.path)) { documents.forget(url) }
        }
        // Discovery only catches up later, slower with many projects. Until then the sidebar would
        // offer the deleted folder as a worktree to add.
        if isGone || deleteFolder {
            let key = Project.worktreeKey(worktree.path)
            gitWorktrees[project.id]?.removeAll { Project.worktreeKey($0.path) == key }
        }
        // A folder that stays on disk would be suggested again right away.
        changingSelection { $0.removeWorktree(id: id, dismiss: !deleteFolder) }
        missingWorktrees.remove(id)
        refreshWorktreeDiscovery()
        if !deleteFolder, !isGone, let removal { registerRestore(removal, comments: comments, in: window) }

        guard deleteFolder, let branch = deleteBranch else { return .notRequested }
        // The user confirmed the name shown in the sheet. If the worktree switched branches since,
        // that name is not what it had checked out, so nothing is deleted on a guess.
        guard checkedOut == branch else {
            return .failed(branch, String(localized: "the worktree no longer had it checked out."))
        }
        do {
            return switch try await git.deleteBranch(branch, in: project.folderURL, mergedHead: mergedHead) {
            case .deleted: .deleted(branch)
            case .keptUnmerged: .keptUnmerged(branch)
            }
        } catch {
            return .failed(branch, error.localizedDescription)
        }
    }

    /// What the remove sheets start out with for `worktree`, from what the sidebar already knows.
    func removalDefaults(for worktree: Worktree, isBusy: Bool) -> WorktreeRemovalDefaults {
        let state = gitState(for: worktree.id)
        return WorktreeRemovalDefaults(
            pullRequest: state?.pullRequest?.state,
            changedFiles: state?.summary?.changedFiles,
            isBusy: isBusy,
            isPlaceholderBranch: worktree.isOnPlaceholderBranch
        )
    }

    private func registeredBranch(ofWorktreeAt path: URL, in project: Project) async -> String? {
        let key = Self.resolvedKey(path)
        return (try? await git.worktrees(of: project.folderURL))?.first { Self.resolvedKey($0.path) == key }?.branch
    }

    /// Files with unsaved edits inside `folder`, for warning before the folder is deleted. Compares
    /// paths as spelled and never touches the disk, so a view body can call it.
    func unsavedDocuments(under folder: URL) -> [URL] {
        let root = Project.worktreeKey(folder) + "/"
        return documents.dirtyURLs.filter { $0.path(percentEncoded: false).hasPrefix(root) }
    }

    enum BranchRemoval: Equatable {
        case notRequested
        case deleted(String)
        case keptUnmerged(String)
        case failed(String, String)
    }

    /// The branch of a checkout changes behind our back whenever the user or
    /// an agent switches branches, so the stored name is only a cache.
    func refreshBranches() {
        guard isGitAvailable else { return }
        // Activation can come several times in a row. One pass at a time, and one more afterwards
        // for whatever changed while it ran.
        guard !branchRefresh.inFlight else {
            branchRefresh.queued = true
            return
        }
        branchRefresh.inFlight = true
        let worktrees = workspace.allWorktrees
        Task {
            let present = await worktreesWithFolders(worktrees)
            for worktree in worktrees {
                // git answers nothing for a folder it cannot reach, the same as for a detached HEAD.
                // The stored name of a worktree on a disk that is not mounted has to outlive that.
                guard present.contains(worktree.id) else { continue }
                let generation = branchGenerations[worktree.id]
                let branch = await git.currentBranch(in: worktree.path)
                // A switch made in the app while git was asked has written the newer name already.
                guard generation == branchGenerations[worktree.id],
                      let current = workspace.worktree(id: worktree.id), current.branch != branch
                else { continue }
                mutate { $0.updateWorktree(id: worktree.id) { $0.branch = branch } }
            }
            branchRefresh.inFlight = false
            if branchRefresh.queued {
                branchRefresh.queued = false
                refreshBranches()
            }
        }
    }

    /// Forgets what is kept per worktree or project once that is gone. Runs with the status poll,
    /// so observed state is only written when something was actually removed.
    func pruneRemovedState(keeping worktrees: Set<Worktree.ID>) {
        if !statusPulses.keys.allSatisfy(worktrees.contains) {
            statusPulses = statusPulses.filter { worktrees.contains($0.key) }
        }
        statusRouter.forget(except: worktrees)
        branchGenerations = branchGenerations.filter { worktrees.contains($0.key) }
        gitStates.forget(except: worktrees)
        let projects = Set(workspace.islands.lazy.flatMap(\.projects).map(\.id))
        if !projectPulses.keys.allSatisfy(projects.contains) {
            projectPulses = projectPulses.filter { projects.contains($0.key) }
        }
        if !islandPulses.keys.allSatisfy({ workspace.island(id: $0) != nil }) {
            islandPulses = islandPulses.filter { workspace.island(id: $0.key) != nil }
        }
        if !projectIcons.keys.allSatisfy(projects.contains) {
            projectIcons = projectIcons.filter { projects.contains($0.key) }
        }
        gitRefresh.fetchedAt = gitRefresh.fetchedAt.filter { projects.contains($0.key) }
        // Not while the workspace on screen is a stand-in for one that could not be loaded: its
        // worktrees are not gone, and neither should their comments be. That holds for a workspace
        // that is never saved, and for the empty one after a quarantine until the user adds to it.
        if isStandInWorkspace, !workspace.allWorktrees.isEmpty { isStandInWorkspace = false }
        // Archived worktrees come back with their comments.
        if canSave, !isStandInWorkspace {
            reviewComments.retain(only: (workspace.allWorktrees + workspace.allArchivedWorktrees).map(\.path))
        }
    }

    // MARK: Sessions

    /// The preset's arguments are copied onto the session, so later edits to the preset don't
    /// change it. Without a preset the session follows the agent's default preset. A nil
    /// `interface` means the one the user prefers for the agent.
    ///
    /// `initialPrompt` goes to the agent when it first starts; see `initialPrompts`. With `select`
    /// false the tab is added behind the one the user is looking at and started right away, since
    /// only sessions on screen start by themselves. `window` is where it is selected otherwise. Nil is
    /// for commands: the window that shows the worktree, which then comes forward, else the active
    /// one. With `splittingFrom` the session gets a new pane next to that tab's.
    /// Returns the new session, or nil when the worktree is gone.
    @discardableResult
    func newSession(
        in worktreeID: Worktree.ID,
        agent: any AgentAdapter,
        preset: LaunchPreset? = nil,
        pane: Pane.ID? = nil,
        interface: SessionInterface? = nil,
        initialPrompt: String? = nil,
        select: Bool = true,
        window: WindowPlace.ID? = nil,
        splittingFrom tab: Tab.ID? = nil
    ) -> Session.ID? {
        guard let worktree = workspace.worktree(id: worktreeID) else { return nil }
        // Numbered per agent, not per preset, so "Claude Code (Opus) 2" means the second Claude tab.
        let siblings = worktree.sessions.filter { $0.agent.rawValue == agent.id }
        let baseTitle = preset.map { "\(agent.displayName) (\($0.title))" } ?? agent.displayName
        let session = Session(
            title: Session.numberedTitle(baseTitle, among: siblings),
            agent: AgentKind(rawValue: agent.id),
            arguments: preset?.arguments,
            interface: .forNewSession(
                of: agent,
                preferred: interface ?? settings.interface(for: agent.id),
                usesPreset: preset != nil,
                onlyInTerminal: !canChat(with: agent, on: worktree.path.machineID)
            ),
            boundary: SessionBoundaryFloor.current
        )
        // Before the session exists in the workspace, since adding or selecting it starts it.
        if let initialPrompt { initialPrompts[session.id] = initialPrompt }
        guard select else {
            addSessionInBackground(session, to: worktreeID, pane: pane)
            return session.id
        }
        // A preset can only ever run in a terminal, so it says nothing about wanting a chat.
        if session.interface == .terminal, agent.acp != nil, preset == nil { SidebarTips.terminalSessionStarted() }
        changingSelection(in: window ?? workspace.window(holding: worktreeID)?.id, keyboard: .wentToTab) {
            let isSplit = if let tab { $0.addSession(session, splittingFrom: tab) } else { false }
            if !isSplit { $0.addSession(session, to: worktreeID, pane: pane) }
            $0.selectSession(session.id)
        }
        if window == nil { bringForwardWindow(showing: worktreeID) }
        return session.id
    }

    /// Adds a session and starts it without changing what the user looks at, so none of what a
    /// change of selection does applies: nothing on screen was replaced or looked at. The one
    /// exception is a pane that showed nothing, which now shows the new tab; `ensureRunning` gives
    /// its terminal the visibility it finds then.
    func addSessionInBackground(_ session: Session, to worktreeID: Worktree.ID, pane: Pane.ID? = nil) {
        mutate { _ = $0.addSession(session, to: worktreeID, pane: pane, select: false) }
        ensureRunning(session.id)
    }

    func renameSession(_ id: Session.ID, to title: String) {
        setTitle(ofSession: id, to: title, custom: true)
    }

    // MARK: Tabs

    func openFile(_ url: URL, in worktreeID: Worktree.ID? = nil, window: WindowPlace.ID? = nil, preview: Bool) {
        open(.file(url), in: worktreeID, window: window, preview: preview)
    }

    func openDiff(path: String, staged: Bool, in worktreeID: Worktree.ID? = nil, window: WindowPlace.ID? = nil, preview: Bool) {
        open(.diff(path: path, staged: staged), in: worktreeID, window: window, preview: preview)
    }

    /// Opens a web page as a tab, or in the browser when that is the user's choice for web links.
    /// `alternate` flips that choice. `session` is the one the link comes from.
    func openWebLink(_ url: URL, alternate: Bool = false, in worktreeID: Worktree.ID? = nil, window: WindowPlace.ID? = nil, from session: Session.ID? = nil) {
        let destination = alternate ? settings.webLinkDestination.other : settings.webLinkDestination
        guard destination == .archipel else {
            openInBrowser(url, in: worktreeID ?? window.flatMap { self.window(id: $0) }?.openWorktree?.id ?? activeWindow.openWorktree?.id, for: session)
            return
        }
        open(.web(url), in: worktreeID, window: window, preview: true)
    }

    /// A link ⌘-clicked in a session's terminal, or clicked in its chat, opens in that session's
    /// worktree, in the window that shows it.
    func openSessionLink(_ link: TerminalLink, alternate: Bool, from sessionID: Session.ID) {
        let worktreeID = workspace.worktree(containing: sessionID)?.id
        let window = worktreeID.flatMap { workspace.window(holding: $0)?.id }
        if case .file = link, !canReachFiles(ofWorktree: worktreeID) { return }
        switch link {
        case .web(let url):
            openWebLink(url, alternate: alternate, in: worktreeID, window: window, from: sessionID)
        case .file(let url, let position) where !isDirectory(url):
            let destination = alternate ? settings.fileLinkDestination.other : settings.fileLinkDestination
            if destination == .archipel {
                // Asked before opening: an editor already showing the file answers at once, a new
                // one picks the request up when its text view is built.
                if let position { EditorReveal.request(url, line: position.line, column: position.column) }
                open(.file(url), in: worktreeID, window: window, preview: true)
            } else {
                // The Files panel's rule: what would run when opened is shown in Finder instead.
                ExternalFileOpen.openOrReveal(url)
            }
        case .file, .mail:
            // Folders have no tab of their own, so they always go to Finder; mail to the mail app.
            link.openExternally()
        }
    }

    /// Whether a file link from the worktree's sessions leads to a file on this Mac. A program on
    /// another machine names files there, and one at the same path here is not the one it means.
    func canReachFiles(ofWorktree id: Worktree.ID?) -> Bool {
        id.flatMap(workspace.worktree(id:)).map { isOnThisMac($0.path) } ?? true
    }

    /// False, with the reason shown, for a file or folder on another machine.
    func isOnThisMac(_ url: URL) -> Bool {
        do {
            try url.requireLocal()
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }

    func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    /// `window` is the one it opens in, nil for the active window. Without a worktree it opens in
    /// that window's open worktree. With `select` false a worktree other than that one stays where
    /// it is, and the tab only becomes the one it shows when the user goes there.
    func open(_ content: TabContent, in worktreeID: Worktree.ID? = nil, window windowID: WindowPlace.ID? = nil, preview: Bool, select: Bool = true) {
        let window = windowID.flatMap(window(id:)) ?? activeWindow
        guard let worktree = worktreeID.flatMap(workspace.worktree(id:)) ?? window.openWorktree else { return }
        // Read before the change: inside it, `workspace` is exclusively borrowed.
        let isElsewhere = worktree.id != window.openWorktree?.id
        let change = { (workspace: inout Workspace) in
            // Opening a preview reuses the pane's preview tab. One with unsaved edits would vanish
            // with its edits still in the buffer and no tab left to save or discard them from.
            for tab in worktree.panes.flatMap(\.tabs) where tab.isPreview {
                if case .file(let url) = tab.content, self.documents.isDirty(url) { workspace.pinTab(id: tab.id) }
            }
            let tab = workspace.openTab(content, in: worktree.id, preview: preview)
            if let tab, isElsewhere, select { workspace.selectTab(id: tab) }
        }
        if isElsewhere, !select {
            mutate(change)
        } else {
            changingSelection(in: window.id, change)
        }
    }

    func pin(tab id: Tab.ID) {
        mutate { $0.pinTab(id: id) }
    }

    /// Returns false, with the reason shown, when a file could not be saved.
    func saveAllDocumentsAndWait() async -> Bool {
        do {
            try await documents.saveAllAndWait()
            return true
        } catch RemoteFiles.Failure.unconfirmed {
            problem = String(localized: "The machine didn't confirm that every file was saved. Your edits are still here, and Archipel checks again once it answers.")
            return false
        } catch {
            problem = String(localized: "Not every file could be saved. \(error.localizedDescription)")
            return false
        }
    }

    /// As above for files of this Mac. Counts one on another machine as not saved.
    func saveAllDocuments() -> Bool {
        do {
            try documents.saveAll()
            return true
        } catch {
            problem = String(localized: "Not every file could be saved. \(error.localizedDescription)")
            return false
        }
    }

    func isLastTab(_ tab: Tab, showing url: URL) -> Bool {
        // By buffer and not by path: a tab that reached the file through a symlink shows the same
        // edits under another path.
        !workspace.allWorktrees.lazy.flatMap(\.panes).flatMap(\.tabs).contains { other in
            guard other.id != tab.id, case .file(let otherURL) = other.content else { return false }
            return documents.sharesBuffer(otherURL, url)
        }
    }

    /// Closes a tab whose question, if it had one, has been answered. The file's buffer is released
    /// by `mutate` once no tab shows the file any more.
    ///
    /// `asked` is the window whose undo brings it back, nil for the key window.
    func closeNow(_ tab: Tab, askedIn asked: WindowPlace.ID? = nil) {
        let closed = workspace.closedTab(id: tab.id)
        // The window showing the tab, whose keyboard may have been in it.
        let window = workspace.worktree(containingTab: tab.id).flatMap { workspace.window(holding: $0.id) }.flatMap { self.window(id: $0.id) }
        changingSelection(in: window?.id) { $0.closeTab(id: tab.id) }
        if let closed { registerReopen(closed, in: asked) }
    }

    /// Whether Split Right does anything: with a tab to spare it always does, and with a single one
    /// it needs a folder to start a session in.
    func canSplit(_ pane: Pane?, in worktreeID: Worktree.ID?) -> Bool {
        guard let pane, !pane.tabs.isEmpty else { return false }
        return pane.tabs.count > 1 || worktreeForNewSession(worktreeID) != nil
    }

    /// Moves the tab into a pane of its own to the right. A pane's only tab stays, since it would
    /// leave an empty pane behind, and a new session of the default agent goes next to it.
    func splitRight(tab id: Tab.ID) {
        guard let worktree = workspace.worktree(containingTab: id), let pane = worktree.panes.first(where: { $0.tabs.contains { $0.id == id } }) else { return }
        guard canSplit(pane, in: worktree.id) else { return }
        if pane.tabs.count > 1 { return split(tab: id) }
        newSession(in: worktree.id, agent: defaultAgent, window: workspace.window(holding: worktree.id)?.id, splittingFrom: id)
    }

    private func split(tab id: Tab.ID) {
        let before = workspace.placement(ofTab: id)
        changingSelection { _ = $0.splitTab(id: id) }
        registerMove(of: id, from: before, actionName: String(localized: "Split Pane"))
    }

    func move(tab id: Tab.ID, toPane pane: Pane.ID, at index: Int? = nil) {
        let before = workspace.placement(ofTab: id)
        changingSelection { $0.moveTab(id: id, toPane: pane, at: index) }
        registerMove(of: id, from: before, actionName: String(localized: "Move Tab"))
    }

    struct SessionInterruption: Identifiable {
        enum Action {
            case close(Tab)
            case restart(fresh: Bool)
            case switchInterface(to: SessionInterface)
        }

        let sessionID: Session.ID
        let action: Action
        // Worded when the user asked, so the dialog does not change under them when the agent
        // finishes while it is up.
        let title: String
        let message: String
        var id: Session.ID { sessionID }

        var confirmLabel: String {
            switch action {
            case .close: String(localized: "Close Tab")
            case .restart: String(localized: "Restart")
            case .switchInterface(.acp): String(localized: "Switch to Chat")
            case .switchInterface(.terminal): String(localized: "Switch to Terminal")
            }
        }
    }

    /// Stopping a session that is working or waiting on an answer throws that turn away, and one
    /// with background tasks takes those down with it, so those ask first. Nil for idle, finished
    /// and exited sessions, which have nothing in flight.
    ///
    /// No hook reports what runs in a shell tab, or a turn of an agent whose hooks are not active,
    /// so for those the terminal is asked; see `foregroundCommand(of:)`. A shell at its prompt
    /// still closes without a question.
    func interruption(of id: Session.ID, by action: SessionInterruption.Action) -> SessionInterruption? {
        guard let session = workspace.session(id: id) else { return nil }
        let activity = activities[id] ?? SessionActivity()
        let state: String
        if activity.isLastKnown {
            state = activity.needsUser ? String(localized: "it may be waiting for you") : String(localized: "it may still be working")
        } else if activity.needsUser {
            state = String(localized: "it is waiting for you")
        } else if activity.isBusy {
            state = String(localized: "it is working")
        } else if activity.backgroundTasks > 0 {
            state = activity.backgroundTasks == 1 ? String(localized: "it is running a background task") : String(localized: "it is running background tasks")
        } else if let command = foregroundCommand(of: id) {
            state = String(localized: "\(command) is running")
        } else if let unseen = unseenWork(of: session) {
            state = unseen
        } else {
            return nil
        }
        // A script or a shell has no conversation to lose or to come back to.
        let agent = effectiveAgent(for: session)
        let isAgent = scriptSessions[id] == nil && agent.acceptsPrompts
        let title: String
        let message: String
        switch action {
        case .close:
            title = String(localized: "Close “\(session.displayTitle)” while \(state)?")
            message = if agent.isDetected {
                // Archipel never resumes a hand-started Claude, so closing loses no conversation.
                String(localized: "\(agent.adapter.displayName) will be stopped.")
            } else if isAgent, session.agentSessionID == nil {
                String(localized: "The agent will be stopped.")
            } else if isAgent, isHistoryAgent(agent.adapter, on: workspace.worktree(containing: id)?.path.machineID) {
                String(localized: "The agent will be stopped. Its conversation is kept, and you can reopen it from History.")
            } else if isAgent {
                String(localized: "The agent will be stopped. History doesn't list its conversations, so only Undo Close Tab brings this one back.")
            } else if mayRunCommand(session) {
                String(localized: "Anything that is running in it will be stopped.")
            } else {
                String(localized: "The running command will be stopped.")
            }
        case .restart(let fresh):
            title = String(localized: "Restart “\(session.displayTitle)” while \(state)?")
            message = if agent.isDetected {
                String(localized: "\(agent.adapter.displayName) will be stopped and the shell starts again.")
            } else if mayRunCommand(session) {
                String(localized: "Anything that is running in it will be stopped and the shell starts again.")
            } else if isPlainShell(session) {
                // Restarting a shell brings back its prompt, not what was typed at it.
                String(localized: "The running command will be stopped and the shell starts again.")
            } else if !isAgent {
                String(localized: "The running command will be stopped and started again.")
            } else if fresh || session.agentSessionID == nil {
                String(localized: "The agent will be stopped and starts again with a new conversation.")
            } else {
                String(localized: "The agent will be stopped. Its conversation is kept and resumes when the session starts again.")
            }
        case .switchInterface(let interface):
            title = switch interface {
            case .acp: String(localized: "Switch “\(session.displayTitle)” to Chat while \(state)?")
            case .terminal: String(localized: "Switch “\(session.displayTitle)” to Terminal while \(state)?")
            }
            // Only agents that can carry the conversation over are offered the switch, unless there
            // is no conversation yet; see `canSwitchInterface`.
            message = if session.agentSessionID == nil {
                String(localized: "The agent will be stopped and starts again with a new conversation.")
            } else if interface == .acp {
                String(localized: "The agent will be stopped. Its conversation is kept and continues in the chat.")
            } else {
                String(localized: "The agent will be stopped. Its conversation is kept and continues in the terminal.")
            }
        }
        return SessionInterruption(sessionID: id, action: action, title: title, message: message)
    }

    /// Kills the process if there is one and starts again, resuming the
    /// agent's conversation unless `fresh` is set.
    func restartSessionNow(_ id: Session.ID, fresh: Bool = false) {
        forgetRemoteProgram(of: id)
        tearDown(id, restarting: true)
        if fresh {
            mutate {
                $0.updateSession(id: id) {
                    $0.agentSessionID = nil
                    $0.agentTitle = nil
                    $0.suggestedTitle = nil
                }
            }
            forgetTitleSuggestion(of: id)
        }
        ensureRunning(id)
    }

    /// For a session that is about to start again although it had ended.
    func forgetActivity(of id: Session.ID) { activities[id] = nil }

    func activity(for id: Session.ID) -> SessionActivity {
        activities[id] ?? SessionActivity()
    }

    /// The one activity that represents a worktree in the sidebar, ranked the way a collapsed
    /// project and the menu bar rank theirs.
    func activity(for worktree: Worktree) -> SessionActivity? {
        rowSubject(of: worktree.attentionIDs, activities: activities).flatMap { activities[$0] }
    }

    var hasWorkingSessions: Bool {
        activities.needThisMacAwake(except: goesOnWithoutThisMac)
    }

    // MARK: Running sessions

    private func devServerSources() -> [Session.ID: any DevServerSource] {
        var sources: [Session.ID: any DevServerSource] = chats
        for (id, terminal) in terminals { sources[id] = terminal }
        return sources
    }

    /// One walk over the workspace rather than two lookups per tab, since this runs on every scan.
    private func resourceSources() -> [Session.ID: ResourceMonitor.Source] {
        var sources: [Session.ID: ResourceMonitor.Source] = [:]
        for worktree in workspace.islands.lazy.flatMap(\.projects).flatMap(\.worktrees) {
            for session in worktree.sessions {
                let program: ResourceMonitor.Source.Program
                let launch: AnyHashable
                // Of a remote one there is only the relay here, which says nothing about the program.
                if let terminal = terminals[session.id], !terminal.isRemote {
                    (program, launch) = (.terminal(terminal), terminal.id)
                } else if let chat = chats[session.id], !worktree.path.isRemote {
                    (program, launch) = (.chat(agent: chat.agentProcessID), ObjectIdentifier(chat))
                } else {
                    continue
                }
                sources[session.id] = .init(
                    program: program,
                    launch: launch,
                    worktreeID: worktree.id,
                    worktreeName: worktree.displayName,
                    origin: "\(worktree.displayName) · \(session.displayTitle)"
                )
            }
            guard !worktree.path.isRemote else { continue }
            for run in worktree.orchestratorRunIDs {
                guard let runtime = orchestrator.entry(for: run)?.runtime else { continue }
                sources[run] = .init(
                    program: .run(agents: runtime.chats.values.compactMap(\.agentProcessID)),
                    launch: ObjectIdentifier(runtime),
                    worktreeID: worktree.id,
                    worktreeName: worktree.displayName,
                    origin: "\(worktree.displayName) · \(runTitle(run))"
                )
            }
        }
        return sources
    }

    /// Starts the session's process unless it has one or already ended. A failed launch or an exit
    /// stays on screen with its message until the user asks to try again; `restartSessionNow` clears
    /// that state before it calls this. Without the check every selection change would relaunch it.
    func ensureRunning(_ id: Session.ID) {
        if launchFailures[id] != nil { return }
        if case .exited? = activities[id]?.status { return }
        guard terminals[id] == nil, chats[id] == nil, let session = workspace.session(id: id),
              let worktree = workspace.worktree(containing: id)
        else { return }
        // Before anything is asked or started for it on this Mac, and for chats and scripts as well.
        if worktree.path.isRemote {
            // Waiting for its machine, maybe without a terminal so far.
            guard remoteSessions[id] == nil else { return }
            if session.agentSessionID != nil { initialPrompts[id] = nil }
            if scriptSessions[id] == nil, session.agent.adapter.capabilities.acceptsPrompts { notifier.requestAuthorizationIfNeeded() }
            launchFailures[id] = nil
            forgetHooks(of: id)
            launchGenerations[id, default: 0] += 1
            launchRemotely(id, in: worktree, launch: launchGenerations[id])
            return
        }
        let isChat = session.effectiveInterface == .acp
        // A chat runs without the terminal engine, so it still works when Ghostty failed to start.
        guard isChat ? chatAgents != nil : terminalApp != nil else {
            // Returning silently would leave the pane on its spinner for good.
            if !isChat {
                launchFailures[id] = String(localized: "The terminal engine failed to start, so this session can't run.")
                apply(.processExited(code: 1), to: id)
            }
            return
        }
        let adapter = session.agent.adapter
        let script = scriptSessions[id]
        // A resumed conversation has had its first message, and sending it again would repeat it.
        if session.agentSessionID != nil { initialPrompts[id] = nil }

        // Here and not at launch: starting an agent is what gives the question its context.
        if script == nil, adapter.capabilities.acceptsPrompts { notifier.requestAuthorizationIfNeeded() }
        launchFailures[id] = nil
        forgetHooks(of: id)
        apply(.launched, to: id)
        launchGenerations[id, default: 0] += 1
        let launch = launchGenerations[id]
        if isChat {
            launchChat(id, adapter: adapter, in: worktree, launch: launch)
            return
        }
        guard let terminalApp else { return }

        let location = WorktreeEnvironment(
            worktreePath: worktree.path,
            rootPath: workspace.project(containing: id)?.folderURL ?? worktree.path,
            branch: worktree.branch
        )
        Task {
            let path = await loginPATH.value
            // A switch from a chat resumes its conversation, which its agent may still be at.
            await waitForStoppingChat(of: id)
            let exported = await LoginEnvironment.exported.value ?? [:]
            // The session may have been closed, started by another path or asked to start
            // something else while we waited.
            guard launch == launchGenerations[id], terminals[id] == nil, workspace.session(id: id) != nil else { return }
            guard FileManager.default.fileExists(atPath: worktree.path.path) else {
                launchFailures[id] = String(localized: "The folder \(worktree.path.path) no longer exists.")
                apply(.processExited(code: 1), to: id)
                return
            }
            // Built only now that the login shell has answered: adapters read the agent's own config
            // where its sessions will look, which can be set in a shell profile alone.
            var command = if let script {
                ScriptLaunch.command(
                    script: script.command,
                    context: LaunchContext(
                        archipelSessionID: id,
                        agentSessionID: nil,
                        hookExecutableURL: hookExecutableURL,
                        socketURL: hookServer.socketURL
                    ),
                    worktree: location
                )
            } else {
                agentCommand(for: session, adapter: adapter, environment: LoginEnvironment.resolvedEnvironment(exported: exported))
                    .adding(location)
            }
            let chosenLocation: ExecutableLocation? = if script == nil, let chosen = settings.executablePath(for: adapter.id) {
                Self.locateExecutable(adapter, override: chosen, inPATH: path)
            } else {
                nil
            }
            if let chosen = chosenLocation?.unusableChosenPath {
                launchFailures[id] = String(localized: "The \(adapter.displayName) executable chosen in Settings, \(chosen), is missing or can't be run.")
                apply(.processExited(code: 127), to: id)
                return
            }
            guard let executable = chosenLocation?.path ?? LoginEnvironment.locate(command.executable, inPATH: path) else {
                launchFailures[id] = String(localized: "\(adapter.displayName) isn't installed, or \"\(command.executable)\" isn't on your PATH.")
                apply(.processExited(code: 127), to: id)
                return
            }
            command.executable = executable
            // Agents take their configuration folder, keys and proxies from what the shell profile
            // exports, none of which an app started from the Dock has.
            command.environment = LoginShellEnvironment.sessionVariables(from: exported).merging(command.environment) { $1 }
            command.environment["PATH"] = path
            // Emptied, not removed: an Archipel started from one of its own tabs has that tab's
            // socket in its environment, and the session would inherit it.
            if !ownsHookSocket { command.environment["ARCHIPEL_SOCKET"] = "" }
            // Only for what runs in the session. `path` above is still what found the executable,
            // so nothing in the support folder can stand in for an agent.
            let commandLine = commandLineSessionEnvironment
            command.environment.merge(commandLine.variables) { $1 }
            if let prefix = commandLine.pathPrefix { command.environment["PATH"] = prefix + ":" + path }

            // Built from the final command, so the agent's folder overrides it names are the ones
            // the process gets. The executable is a full path by now, as wrapping requires.
            let profile: Result<URL?, BoundedLaunchError>
            let sessionEnvironment = LoginEnvironment.resolvedEnvironment(exported: exported).merging(command.environment) { $1 }
            do throws(BoundedLaunchError) {
                profile = .success(try await boundaryProfile(for: .session(id), in: worktree, adapter: adapter, environment: sessionEnvironment))
            } catch {
                profile = .failure(error)
            }
            guard launch == launchGenerations[id], terminals[id] == nil, workspace.session(id: id) != nil else {
                // Closed while git answered, after its profile was already cleaned up.
                if workspace.session(id: id) == nil { removeBoundaryProfile(of: id) }
                return
            }

            do {
                // `command` itself stays as built: the model is read from the agent's own arguments.
                let started = try profile.get().map { profile in
                    var bounded = adapter.boundedLaunch(command)
                    bounded.environment.merge(boundedSessionEnvironment) { $1 }
                    return try BoundedLaunch.wrap(bounded, profile: profile)
                } ?? command
                let terminal = try terminalApp.makeSession(.init(
                    workingDirectory: worktree.path,
                    command: started.shellCommandLine,
                    environment: started.environment,
                    waitAfterCommand: true
                ))
                terminals[id] = terminal
                // Only now: a launch that failed above keeps it for Restart.
                initialPrompts[id] = nil
                terminalStartTimes[id] = .now
                let launched = script == nil ? adapter.launchedModel(in: command.arguments) : nil
                if launchedModels[id] != launched { launchedModels[id] = launched }
                terminal.setOccluded(!sessionIDsOnScreen.contains(id))
                observe(terminal, for: id)
                if script?.kind == .setup {
                    // A setup script is a job with an end, so the sidebar shows it as busy until it exits.
                    apply(.activity, to: id)
                } else if !adapter.capabilities.reportsLifecycleThroughHooks || !ownsHookSocket, !hookedSessions.contains(id) {
                    // An agent without hooks never announces itself, so it would sit on
                    // "starting" forever without this. The same goes for one whose hooks have
                    // no socket to report to.
                    apply(.sessionStarted, to: id)
                }
            } catch {
                launchFailures[id] = error.localizedDescription
                apply(.processExited(code: 1), to: id)
            }
        }
    }

    /// `environment` is the login shell's laid over the app's own; see `LaunchContext.environment`.
    private func agentCommand(for session: Session, adapter: any AgentAdapter, environment: [String: String]) -> LaunchCommand {
        agentCommand(for: session, adapter: adapter) { agentSessionID in
            LaunchContext(
                archipelSessionID: session.id,
                agentSessionID: agentSessionID,
                hookExecutableURL: hookExecutableURL,
                stableHookURL: stableHookURL,
                socketURL: hookServer.socketURL,
                supportDirectory: Self.supportDirectory,
                environment: environment,
                homeDirectory: FileManager.default.homeDirectoryForCurrentUser
            )
        }
    }

    /// `context` makes the one for the machine the session runs on, given the conversation id.
    func agentCommand(for session: Session, adapter: any AgentAdapter, context makeContext: (String?) -> LaunchContext) -> LaunchCommand {
        // Some agents let us choose the conversation id up front. It is only
        // persisted once a hook confirms it, so a session that never really
        // started is not "resumed" into an error on the next launch.
        let presetID = adapter.capabilities.sessionID == .presetByApp ? adapter.makePresetSessionID() : nil
        // The workspace file can hold an id saved before ids were checked, and it is about to
        // become a word on the agent's command line. One that does not look like an id is not
        // resumed.
        let savedID = session.agentSessionID.flatMap { adapter.acceptsSessionID($0) ? $0 : nil }
        let context = makeContext(savedID ?? presetID)
        var command = adapter.launchCommand(for: context)
        if savedID != nil, let resume = adapter.resumeCommand(for: context) {
            command = resume
        }
        if adapter.capabilities.acceptsPrompts {
            command.arguments += session.arguments.map(ArgumentSplitter.split) ?? settings.extraArguments(for: adapter.id)
            // Last, since the prompt ends the options. A resume never gets it.
            if savedID == nil, let prompt = initialPrompts[session.id] {
                command.arguments += adapter.initialPromptArguments(prompt)
            }
        }
        return command
    }

    func observe(_ terminal: TerminalSession, for id: Session.ID) {
        terminal.onInput = { [weak self] in self?.noteInput($0, in: id) }
        eventTasks[id] = Task { [weak self] in
            for await event in terminal.events {
                guard let self else { return }
                switch event {
                case .notification(_, let body):
                    self.receiveTerminalNotification(body, for: id)
                case .bell:
                    self.apply(.bell, to: id)
                case .childExited(let exitCode):
                    if self.remoteSurfaceEnded(id, exitCode: exitCode) { break }
                    let isShell = self.effectiveAgent(for: id)?.kind == .shell && self.scriptSessions[id] == nil
                    // After `exec claude` the tab ends with the agent. That is an exit, not the shell returning.
                    self.forgetRuntimeAgent(id)
                    self.apply(.processExited(code: Int32(truncatingIfNeeded: exitCode), isShell: isShell), to: id)
                case .titleChanged(let title):
                    self.receiveTerminalTitle(title, for: id)
                    self.checkForInterruptionSoon(id)
                    // Shells retitle the tab for each command, so a title change is the quickest sign
                    // that the user started or left an agent.
                    self.checkForegroundSoon(id)
                case .progress(let progress):
                    self.receiveProgress(progress, for: id)
                    self.checkForInterruptionSoon(id)
                case .openLink(let link, let alternate):
                    self.openSessionLink(link, alternate: alternate, from: id)
                case .openRemotePath(let path):
                    self.openRemoteTerminalPath(path, from: id)
                case .workingDirectoryChanged, .closeRequested:
                    break
                }
            }
        }
    }

    private func receiveTerminalNotification(_ body: String, for id: Session.ID) {
        guard let agent = effectiveAgent(for: id) else { return }
        let hooked = agent.reportsLifecycleThroughHooks
        // Hooks report the same moments with more detail, and Claude's
        // "waiting for input" notification would turn a finished turn
        // back into an attention state.
        guard !hooked || agent.adapter.announcesPromptsInTerminal else { return }
        // A detected agent resolves to its own adapter too, so a hand-started Claude reads its
        // notifications the way Claude writes them.
        guard let reason = agent.adapter.attentionReason(forTerminalNotification: body) else { return }
        // With hooks the approval was described already, and the notification only says that
        // the user is asked about it.
        let event: AgentEvent = if hooked, reason == .permission {
            .attentionConfirmed(reason, message: body)
        } else if activity(for: id).pendingRequest.map({ $0.reason == reason && $0.summary == nil }) == true {
            // Its cleared progress already showed that it asks something, and this says what.
            .attentionReminder(reason, message: body)
        } else {
            .attentionRequested(reason, message: body)
        }
        apply(event, to: id)
    }

    /// Agents name their conversation through the terminal title, usually
    /// behind a status glyph or spinner character that we do not want in a tab.
    private func receiveTerminalTitle(_ raw: String, for id: Session.ID) {
        guard let session = workspace.session(id: id),
              let title = session.agent.adapter.conversationTitle(fromTerminalTitle: raw),
              session.agentTitle != title
        else { return }
        mutate { $0.updateSession(id: id) { $0.agentTitle = title } }
    }

    /// A restart keeps what belongs to the session rather than its process: the script it reruns and
    /// review comments still waiting to be delivered.
    func tearDown(_ id: Session.ID, restarting: Bool = false) {
        forgetRuntimeAgent(id)
        eventTasks.removeValue(forKey: id)?.cancel()
        terminals.removeValue(forKey: id)?.close()
        // Its chat is going away either way, and a restarted chat asks for a sign-in afresh.
        endSignIn(of: id)
        dropRemote(id)
        let closedChat = chats.removeValue(forKey: id)
        if let closedChat {
            // Also of a closed one: undoing the close or restoring the archive brings the session back.
            unsentPrompts.take(from: closedChat, of: id)
            if restarting {
                stopReplacedChat(closedChat, of: id)
            } else {
                stopClosedChat(closedChat, of: id)
            }
        }
        terminalStartTimes[id] = nil
        forgetInterruptions(of: id)
        taskWatches[id] = nil
        halfTypedPrompts.remove(id)
        statusRouter.seen(id)
        activities[id] = nil
        forgetAttentionLine(of: id)
        launchFailures[id] = nil
        // Whatever Claude reported belongs to the process that is gone, and a restart as a chat or
        // another interface must not show it. The status line names the model again within moments.
        if sessionModels[id] != nil { sessionModels[id] = nil }
        if launchedModels[id] != nil { launchedModels[id] = nil }
        if !restarting {
            launchGenerations[id] = nil
            // A closed chat's own stop stays: undoing the close has to wait for it.
            if closedChat == nil { stoppingChats[id] = nil }
            scriptSessions[id] = nil
            removeBoundaryProfile(of: id)
            pendingReviews[id] = nil
            initialPrompts[id] = nil
            forgetContext(of: id)
        }
        notifier.clear(sessionID: id)
    }

    func receive(_ message: HookMessage) {
        let session = workspace.session(id: message.sessionID)
        let facts = session.map {
            HookIntake.SessionFacts(
                agent: $0.agent,
                interface: $0.effectiveInterface,
                isPlainShell: isPlainShell($0),
                agentSessionID: $0.agentSessionID,
                launchedAt: terminalStartTimes[$0.id]
            )
        }
        let effects = hookIntake.receive(message, session: facts)
        syncHookedSessions()
        let id = message.sessionID
        // What this one does happens on the machine all the same.
        if message.decoded.event != nil, remoteSessions[id]?.claude != nil { lookSoon(afterReportOf: id) }
        for effect in effects {
            switch effect {
            case .recordUsage(let reading):
                recordUsage(reading)
            case .userSettingsHook(let agent):
                receiveUserSettingsHook(message, from: agent, for: id)
            case .hookTrust(let verdict, let agent):
                // Remembered so Settings can say whether the hooks are trusted, even before the next
                // session. Compared first: this runs for every hook, and the setting writes to disk.
                let token = verdict == .trusted ? hookTrustToken(for: agent.adapter) : nil
                if settings.trustedHookToken(for: agent.rawValue) != token { settings.setTrustedHookToken(token, for: agent.rawValue) }
            case .model(let model):
                if sessionModels[id] != model { sessionModels[id] = model }
            case .context(let context):
                recordContext(context, for: id)
            case .contextCleared:
                forgetContext(of: id)
            case .transcriptPath(let path):
                interruptionWatches[id, default: InterruptionWatch()].transcriptPath = path
                noteTranscript(path, for: id)
            case .checkConversation:
                checkForInterruptionSoon(id)
            case .saveAgentSessionID(let agentSessionID):
                mutate { $0.updateSession(id: id) { $0.agentSessionID = agentSessionID } }
            case .conversationEvent:
                interruptionWatches[id, default: InterruptionWatch()].lastEventAt = .now
            case .event(let event):
                apply(event, to: id)
                // The turn's last request has made it into the transcript by now.
                if case .turnFinished = event { refreshPromptCache(for: id) }
            case .submittedPrompt(let prompt):
                suggestTitle(for: id, fromPrompt: prompt)
            case .usageMayHaveChanged(let agent):
                refreshUsage(of: agent.adapter)
            }
        }
    }

    /// The agent may be trusted differently after a (re)launch, so it has to prove its hooks again.
    private func forgetHooks(of id: Session.ID) {
        hookIntake.forgetHooks(of: id)
        syncHookedSessions()
    }

    private func syncHookedSessions() {
        if hookedSessions != hookIntake.hookedSessions { hookedSessions = hookIntake.hookedSessions }
    }

    /// What the agent's trust of its hooks is bound to this launch, or nil when nothing can be
    /// trusted: the agent does not ask, or there is no stable link for its hooks to run.
    func hookTrustToken(for adapter: any AgentAdapter) -> String? {
        stableHookURL.flatMap(adapter.hookTrustToken(link:))
    }

    /// Whether the agent's latest sessions ran the hooks this launch gives them, going by what they
    /// sent. The agent skips hooks it was not told to trust, so until the user has confirmed them,
    /// and again after the trust was taken back, its status comes from its fallback sources.
    func hooksAreTrusted(by adapter: any AgentAdapter) -> Bool {
        guard let token = hookTrustToken(for: adapter) else { return false }
        return settings.trustedHookToken(for: adapter.id) == token
    }

    func apply(_ event: AgentEvent, to id: Session.ID) {
        guard attentionSubject(id) != nil else { return }
        var activity = activities[id] ?? SessionActivity()
        let before = activity
        let viewed = isBeingViewed(id)
        let event = addingUnhandledEnds(to: event, of: id).listing(remoteSessions[id]?.claudeTasks ?? [])
        activity.apply(event, isBeingViewed: viewed)
        noteTasks(event, for: id, before: before)
        let isOver = if case .backgroundTasksEnded = event { true } else { false }
        commit(activity, replacing: before, of: id, viewed: viewed, isOver: isOver)
    }

    /// `isOver` is true when a background task was stopped and no further turn will follow.
    func commit(_ activity: SessionActivity, replacing before: SessionActivity, of id: Session.ID, viewed: Bool, isOver: Bool = false) {
        // Most hook events (a tool call while already working) change nothing, and writing anyway would
        // re-render every view that reads `activities`.
        guard activity != before, let subject = attentionSubject(id) else { return }
        store(activity, replacing: before, of: id)
        let statusChanged = activity.status != before.status
        let worktree = worktree(of: subject)
        let effects = statusRouter.route(StatusRouter.Change(
            // As stored, which also says whether its machine can be reached.
            id: id, from: before, to: activities[id] ?? activity, in: worktree, activities: activities,
            isViewed: viewed, isAppActive: NSApp.isActive, isOver: isOver
        ))
        if let glow = effects.glow, let worktreeID = worktree?.id {
            for target in pulseTargets(for: worktreeID) { play(glow, on: target) }
        }
        // Before posting: buttons on an older notification of this session must not answer whatever comes next.
        if effects.outdatesNotification { notifier.invalidate(sessionID: id) }
        if effects.notifies { notify(subject, activity: activity) }
        // What follows a session's status, such as delivering review comments, is about sessions.
        if statusChanged, case .session = subject {
            sessionStatusChanged(id, from: before.status, to: activity.status)
        }
    }

    /// What every change of a session's activity needs, whether an agent reported it or the app
    /// brought it about.
    private func store(_ activity: SessionActivity, replacing before: SessionActivity, of id: Session.ID) {
        var activity = activity
        // A chat goes on from its journal without the machine, and brings back a turn that may be long over.
        activity.isOutOfTouch = isOutOfTouch(id, doing: activity)
        activities[id] = activity
        noteRemoteStatus(activity, of: id)
        // Before `notify`, which looks for the line this starts.
        if activity.lastMessage != before.lastMessage { attentionMessageChanged(of: id, to: activity) }
        scheduleSubagentExpiry()
        watchHeldResults()
    }

    /// A subagent whose stop got lost keeps its worktree busy until something prunes it, and no
    /// further event may come. So a timer prunes at the earliest expiry.
    private func scheduleSubagentExpiry() {
        let next = activities.values.compactMap(\.subagents.nextExpiry).min()
        guard next != subagentExpiry?.date else { return }
        subagentExpiry?.task.cancel()
        guard let next else {
            subagentExpiry = nil
            return
        }
        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            self?.expireQuietSubagents()
        }
        subagentExpiry = (next, task)
    }

    /// For a run that was already over when it was loaded.
    func restoreEnded(_ id: UUID, as activity: SessionActivity) {
        // One brought back while the app runs may still hold a result nobody has seen.
        if activities[id]?.completedTurn != true { activities[id] = activity }
    }

    /// The machine of a session or run was lost or is back. Not through `commit`: nothing has happened that anyone
    /// should hear of.
    func contactChanged(of id: Session.ID) {
        guard let activity = activities[id] else { return }
        let isOutOfTouch = isOutOfTouch(id, doing: activity)
        if activity.isOutOfTouch != isOutOfTouch { activities[id]?.isOutOfTouch = isOutOfTouch }
    }

    /// For a session whose activity is no longer this Mac's to follow.
    func setIdle(_ id: Session.ID) {
        activities[id] = SessionActivity(status: .finished)
        notifier.invalidate(sessionID: id)
        scheduleSubagentExpiry()
    }

    private func expireQuietSubagents() {
        subagentExpiry = nil
        let now = Date()
        // One session at a time, so the worktree's result glows when its last busy session settles.
        for (id, before) in activities {
            var activity = before
            activity.expireSubagents(at: now)
            commit(activity, replacing: before, of: id, viewed: isBeingViewed(id))
        }
        scheduleSubagentExpiry()
    }

    private func notify(_ subject: AttentionSubject, activity: SessionActivity) {
        if case .needsAttention = activity.status { bounceDock() }
        let enabled = switch activity.status {
        case .needsAttention: settings.notifiesWhenAttentionNeeded
        case .finished: settings.notifiesWhenFinished
        case .exited: settings.notifiesWhenExited
        case .notStarted, .starting, .working: false
        }
        guard enabled else { return }
        if settings.suppressesNotificationsWhileActive, NSApp.isActive { return }
        let worktree = worktree(of: subject)
        let project = worktree.flatMap { workspace.project(containingWorktree: $0.id) }
        let island = project.flatMap { project in workspace.islands.first { $0.projects.contains { $0.id == project.id } } }
        let location = [island?.name, project?.name, worktree?.branch]
        deliverNotification(
            subject: subject,
            activity: activity,
            title: "\(subject.title): \(activity.label)",
            subtitle: location.compactMap(\.self).joined(separator: " / ")
        )
    }

    /// For a state the app brings about itself, such as answering a prompt from a notification. No
    /// hook reports it back, or not reliably: Claude sends nothing when a request is denied.
    func resolveAttention(of id: Session.ID, to status: SessionStatus) {
        guard let before = activities[id] else { return }
        var activity = before
        activity.resolveRequest(to: status)
        store(activity, replacing: before, of: id)
        notifier.clear(sessionID: id)
        // Another request was waiting behind the answered one. Its banner was replaced by the
        // one just used, so without a new one nothing would say that the session still waits.
        if activity.needsUser, let session = workspace.session(id: id), !isBeingViewed(id) {
            notify(.session(session), activity: activity)
        }
        if activity.status != before.status { sessionStatusChanged(id, from: before.status, to: activity.status) }
    }

    /// See `SessionActivity.promptLeftScreen(isDismissal:)`.
    func promptLeftScreen(of id: Session.ID, isDismissal: Bool) {
        guard let before = activities[id] else { return }
        var activity = before
        activity.promptLeftScreen(isDismissal: isDismissal)
        store(activity, replacing: before, of: id)
        notifier.clear(sessionID: id)
        if activity.status != before.status { sessionStatusChanged(id, from: before.status, to: activity.status) }
    }

    /// Independent of the banner settings: it is its own opt-in. Held back while sharing the screen
    /// for the same reason banners are.
    private func bounceDock() {
        guard settings.bouncesDockForAttention, !NSApp.isActive else { return }
        if settings.holdsNotificationsWhileSharingScreen, ScreenSharingDetector.isSharing() { return }
        dockAttentionRequest = NSApp.requestUserAttention(.informationalRequest)
    }

    /// Follows `workspaceAttention`, which calls this when it changes. The one other caller is the
    /// setting that turns the badge on and off.
    func refreshDockBadge() {
        notifier.setDockBadge(settings.showsDockBadge ? workspaceAttention.dockBadge : 0)
    }

    private func refreshAttention() {
        var total = AttentionSummary.zero
        var islands: [Island.ID: AttentionSummary] = [:]
        for island in workspace.islands {
            let summary = attentionSummary(of: island, activities: activities)
            islands[island.id] = summary
            total = total + summary
        }
        // Runs on every activity write and every mutation, nearly all of which change no count.
        if islands != islandAttention { islandAttention = islands }
        if total != workspaceAttention {
            if total.needsAttention > workspaceAttention.needsAttention { SidebarTips.agentWaited() }
            workspaceAttention = total
            refreshDockBadge()
        }
    }

    // MARK: Pane focus

    /// The id of the scene every window of a place belongs to.
    static let mainWindowID = "main"

    /// Tabs, panes and their frames belong to the windows of places only. Settings and the menu bar
    /// panel are windows of the same app, so anything that acts on "the window" has to check.
    func isMainWindow(_ window: NSWindow?) -> Bool {
        self.window(for: window) != nil
    }

    /// A terminal is an AppKit view that swallows its own clicks, so SwiftUI gestures on the pane
    /// never see them. Watching mouse-downs is the only way to know which pane the user is in.
    /// Clicking into a pane focuses it and, like typing into a session, counts as having seen what
    /// it finished or asked. Apart from selecting the session, nothing else clears its unread state.
    private func watchSessionInteraction() {
        // Before the click is delivered, so what it does acts on the window it landed in. A
        // right-click does not make a window key, yet the context menu it opens is about that window.
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            if let self, let window = self.window(for: event.window) ?? self.window(for: event.window?.sheetParent) {
                self.setActiveWindow(window.id)
            }
            return event
        }
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            // The monitor sees clicks in every window of the app, and a point in Settings or the menu
            // bar panel would otherwise be hit-tested against pane frames of a main window.
            // The palette and the tab switcher cover the panes: a click on one of their rows is not
            // a click into the pane underneath, and the command it runs acts on the focused pane.
            if let self, let window = self.window(for: event.window), let nsWindow = window.nsWindow, nsWindow.sheets.isEmpty,
               !window.isOverlayPresented, let content = nsWindow.contentView {
                let point = CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)
                let panes = window.openWorktree?.panes ?? []
                if let pane = panes.first(where: { window.paneFrames[$0.id]?.contains(point) == true }) {
                    let entered = window.openWorktree?.focusedPaneID != pane.id
                    window.focus(pane: pane.id)
                    if entered { window.enteredPane() }
                    if let id = pane.selectedTab?.content.statusID { self.acknowledge(id) }
                }
            }
            return event
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // A right-click or a drop can leave a background window active while the keyboard stays
            // here, and a shortcut is meant for the window that has the keys.
            if let self, let window = self.window(for: event.window) ?? self.window(for: event.window?.sheetParent) {
                self.setActiveWindow(window.id)
            }
            // Runs on every key press. Skip the view walk when nothing is unread or waiting, unless
            // the key is the one that sends a prompt off or stops a turn.
            let submits = Self.submitsInput(event)
            let effect = Self.promptKeyEffect(of: event)
            let interrupts = effect == .dismisses
            if let self, submits || interrupts || self.activities.values.contains(where: { $0.unread || $0.needsUser }),
               let responder = event.window?.firstResponder as? NSView,
               let id = self.terminals.first(where: { responder.isDescendant(of: $0.value.view) })?.key {
                self.acknowledge(id)
                if submits { self.noteSubmittedInput(to: id) }
                if interrupts { self.checkForInterruptionSoon(id) }
                if let effect { self.checkForAnswerSoon(id, after: effect) }
            }
            return event
        }
    }

    /// Cheap enough for every key press: only an unread session does any work, or one whose request
    /// was marked as read without being answered.
    func acknowledge(_ id: Session.ID) {
        guard activities[id]?.unread == true || hasUnreportedRequest(id) else { return }
        markViewed(id)
    }

    /// Return or Enter, the keys an agent takes as "send this". Not with Command, which is a
    /// shortcut of the app or of Ghostty.
    private static func submitsInput(_ event: NSEvent) -> Bool {
        (event.keyCode == 36 || event.keyCode == 76) && !event.modifierFlags.contains(.command)
    }

    /// Nil with Command, which never reaches the agent. A key that dismisses a prompt also stops a turn.
    private static func promptKeyEffect(of event: NSEvent) -> PromptKeyEffect? {
        guard !event.modifierFlags.contains(.command) else { return nil }
        return PromptKeyEffect(
            characters: event.charactersIgnoringModifiers,
            hasControl: event.modifierFlags.contains(.control),
            hasOption: event.modifierFlags.contains(.option)
        )
    }

    /// An agent whose hooks do not report its turns never says that one began. What the user sends
    /// it is the only sign of one, and what closing its tab goes by; see `UnreportedWork`.
    private func noteSubmittedInput(to id: Session.ID) {
        // Once, since every write renders the panes of remote sessions.
        if remoteSessions[id]?.shell.hasInput == false { remoteSessions[id]?.shell.hasInput = true }
        guard let session = workspace.session(id: id), session.agent != .shell, scriptSessions[id] == nil,
              !effectiveAgent(for: session).reportsLifecycleThroughHooks,
              // Written once per turn, since every write re-renders what reads `activities`.
              activities[id]?.awaitsTurnEnd == false
        else { return }
        activities[id]?.inputSubmitted()
    }

    // MARK: Persistence

    func mutate(_ change: (inout Workspace) -> Void) {
        let sessionsBefore = workspace.allSessionIDs
        let filesBefore = openFileURLs
        let remoteBefore = workspace.allWorktrees.filter(\.path.isRemote).flatMap { worktree in
            worktree.sessions.map { (id: $0.id, remoteID: $0.remoteID, machine: worktree.path.machineID, isShell: $0.agent == .shell) }
        }
        change(&workspace)
        syncWindowModels()
        // Whichever way a session leaves the workspace (closing its tab, removing its worktree,
        // project or island), its terminal and live state must go with it.
        let gone = sessionsBefore.subtracting(workspace.allSessionIDs)
        // Closing the terminal of a program on another machine only looks away from it.
        for session in remoteBefore where gone.contains(session.id) {
            // An agent may have been installed in it.
            if session.isShell, let machine = session.machine, remoteMachines.connections[machine]?.system != nil {
                refreshAgentAvailability(on: machine)
            }
            endRemoteSession(session.id, remoteID: session.remoteID, on: session.machine)
        }
        for id in gone { tearDown(id) }
        // Same for file buffers, which otherwise hold the whole text and undo history until quit.
        // A dirty one is kept: the quit prompt is then the last chance to save those edits.
        for url in filesBefore.subtracting(openFileURLs) where !documents.isDirty(url) { documents.close(url) }
        webPages.retain(only: webTabIDs)
        diffViewers.retain(only: diffTabIDs)
        closeUnusedPorts(webTabs: webTabIDs)
        for run in orchestrator.retain(only: workspace.allOrchestratorRunIDs) {
            activities[run.id] = nil
            notifier.clear(sessionID: run.id)
            forgetAttentionLine(of: run.id)
            removeSnapshots(of: run)
            removeBoundaryProfiles(ofRun: run.id)
        }
        // A run tab that came back, by undoing its close, finds its run again.
        loadOrchestratorRuns()
        refreshAttention()
        syncGitWatchers()
        SidebarTips.workspaceChanged(workspace)
        // Here rather than in changingSelection so clicking into another pane counts too.
        if let id = activeWindow.focusedTab?.id { recentTabs.visit(id) }
        saveSoon()
    }

    /// Saves once things have been quiet for a moment, but never later than `longestSaveDelay`
    /// after the first change: an agent that retitles its terminal several times a second would
    /// otherwise push the save back for as long as it works.
    func saveSoon() {
        let now = ContinuousClock.now
        let first = unsavedSince ?? now
        unsavedSince = first
        let deadline = min(now.advanced(by: Self.saveQuietTime), first.advanced(by: Self.longestSaveDelay))
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    private static let saveQuietTime = Duration.milliseconds(400)
    private static let longestSaveDelay = Duration.seconds(2)

    private var openFileURLs: Set<URL> {
        var urls = Set<URL>()
        for tab in workspace.allWorktrees.lazy.flatMap(\.panes).flatMap(\.tabs) {
            // Standardized like FileDocumentStore's keys, so two spellings of one path count as one file.
            if case .file(let url) = tab.content { urls.insert(url.standardizedFileURL) }
        }
        return urls
    }

    private var webTabIDs: Set<Tab.ID> {
        var ids = Set<Tab.ID>()
        for tab in workspace.allWorktrees.lazy.flatMap(\.panes).flatMap(\.tabs) {
            if case .web = tab.content { ids.insert(tab.id) }
        }
        return ids
    }

    private var diffTabIDs: Set<Tab.ID> {
        var ids = Set<Tab.ID>()
        for tab in workspace.allWorktrees.lazy.flatMap(\.panes).flatMap(\.tabs) {
            if case .diff = tab.content { ids.insert(tab.id) }
        }
        return ids
    }

    /// True only when the workspace is on disk now. Archiving deletes a folder right after this
    /// and must know that the entry needed to bring it back was really written.
    @discardableResult
    func saveNow() -> Bool {
        saveTask?.cancel()
        unsavedSince = nil
        guard canSave else { return false }
        UserDefaults.standard.set(recentTabs.ids.map(\.uuidString), forKey: Self.recentTabsKey)
        // Added to what is written only: the layouts live on the window models, and every write of
        // `workspace` re-renders whatever reads it, in the middle of a column's slide too.
        var saved = workspace
        for window in windowModels { saved.setLayout(window.layout, ofWindow: window.id) }
        do {
            try store.save(saved)
            return true
        } catch {
            problem = String(localized: "The workspace couldn't be saved. \(error.localizedDescription)")
            return false
        }
    }

    func shutDown() {
        isShuttingDown = true
        liveActivity.endBeforeQuitting()
        saveNow()
        reviewComments.saveNow()
        hookServer.stop()
        controlServer?.stop()
        boundedControlServer?.stop()
        stopGitWatching()
        for terminal in terminals.values { terminal.close() }
        endClaudesHere()
        // Quitting cannot wait the seconds `shutDown()` gives each agent, and unlike a
        // terminal's process, nothing else would end a chat's agent when the app goes.
        for chat in chats.values { chat.terminateNow() }
        orchestrator.terminateAll()
        modelCatalogs.terminateAll()
        agentSuggestions.oneShots.terminateAll()
        // Chats already let go of, by a restart, a switch or a closed tab, may still be waiting
        // for their agent to exit.
        ChatSession.terminateAllAgents()
        // Those of a run have to end now, and what was asked for above comes too late on a machine.
        RemoteChatAgent.endErrandsBeforeQuitting()
        // Last, or an agent on a machine that is just being ended would never hear of it.
        remoteMachines.disconnectAll()
    }
}
