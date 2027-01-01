import ACPKit
import ArchipelCore
import EditorUI
import Foundation
import Observation

/// One chat with an agent: the process, the conversation and everything its view shows.
///
/// Views read the properties directly. The owner sets `onEvent`, calls `start()` once, and
/// `shutDown()` (or `terminateNow()` at app quit) when the tab closes. Protocol details such as
/// replay bracketing, sign-in errors at odd places and agents that never finish a rejected tool
/// call are handled here and do not leak out.
@MainActor @Observable
public final class ChatSession {
    // MARK: State for the view

    public internal(set) var phase: Phase
    public internal(set) var transcript: ChatTranscript
    public internal(set) var isTurnRunning = false
    /// The agent replies without a prompt, to a background task that ended, or is about to.
    public internal(set) var isReplyingUnprompted = false
    /// Set by `cancel()` until the turn has ended, so the stop button can show it is stopping.
    public internal(set) var isCancelling = false
    /// Set when the agent went on with the turn for a while after `cancel()`. Stop works again
    /// then, and stops the agent itself, since one that ignores a cancel is in no known state.
    public internal(set) var isCancelIgnored = false
    /// Open permission requests, oldest first. The first one is the one to show.
    public internal(set) var permissionRequests: [ChatPermissionRequest] = []
    /// Open questions from the agent, oldest first. `pendingRequest` says which of these and the
    /// permission requests to show.
    public internal(set) var elicitations: [ChatElicitation] = [] {
        didSet { elicitationsChanged() }
    }
    /// What the user is typing. `send()` takes it and clears it.
    public var draft = ""
    /// Prompts sent while a turn was running, oldest first. Each goes out when the turn before
    /// it ends; a turn that is stopped or fails gives them back to the draft instead.
    public internal(set) var queuedPrompts: [QueuedPrompt] = []
    /// Counts requests to put the cursor in the composer. The view focuses its field whenever
    /// this changes, which lets the app ask for focus without knowing the view.
    public internal(set) var composerFocusRequests = 0
    /// Files to send with the next prompt, as file URLs or, for ones on the machine of an agent
    /// elsewhere, remote ones. Images go as image data when the agent accepts images, everything
    /// else as links the agent reads itself. Add with `addAttachments(_:)`, which knows what an agent on
    /// another machine cannot be given.
    public var attachments: [URL] = []
    /// The agent's name and version, once it started.
    public internal(set) var agentInfo: Implementation?
    public internal(set) var promptCapabilities = AgentCapabilities.Prompt()
    /// True when an earlier conversation was resumed or replaced without its messages, so the
    /// view can say "Earlier messages aren't available".
    public internal(set) var isHistoryUnavailable = false
    /// Why the last turn failed, shown under the last message. Cleared by the next send.
    public internal(set) var turnError: String?
    /// A passing problem, such as a setting the agent refused to change. Dismiss with
    /// `dismissNotice()`; the next action clears it too.
    public internal(set) var notice: String?
    /// What the agent itself told the user, oldest first and at most `maximumAgentNotices`.
    /// Each stays until `dismissAgentNotice(_:)`. Never filled from replayed history.
    public internal(set) var agentNotices: [ChatAgentNotice] = []
    /// Names of the configured MCP servers the agent could not be given because it lacks their
    /// transport, from the latest attempt to open a session.
    public internal(set) var skippedMCPServers: [String] = []
    /// The agent's id for this conversation, once a session is open.
    public internal(set) var agentSessionID: String?
    /// The chat waits for the agent's machine, which is offline or not attached to yet. Everything
    /// but the agent's settings can still be used; what is sent goes out when the machine is back.
    public var isWaitingForMachine: Bool { !isMachineReachable || isAttaching }
    var isMachineReachable = true
    /// Going on with an agent from an earlier run and not connected to it yet.
    var isAttaching = false
    /// Its machine has the agent, which is stuck and can't be attached to.
    var isAgentSilent = false
    /// Whether `agentSessionID` names a conversation worth resuming: restored, or used by a prompt.
    public internal(set) var isAgentSessionIDConfirmed = false
    /// The agent's name as the user knows it, such as "Claude Code".
    public let agentName: String

    /// Receives lifecycle events. Set it before `start()`. Nothing is sent after `shutDown()` or
    /// `terminateNow()`.
    @ObservationIgnored public var onEvent: (@MainActor (Event) -> Void)?

    // MARK: Internal state

    /// Nil for preview sessions, which never start.
    let configuration: Configuration?
    /// The diffs of this chat's edits, worked out once each, off the main actor.
    @ObservationIgnored let diffCache = DiffCache()
    /// The images in this chat's tool calls, decoded once each, off the main actor.
    @ObservationIgnored let imageCache = ToolImageCache()
    /// Where large contents of old tool calls are, once there are any.
    @ObservationIgnored var contentStore: ContentStore?
    @ObservationIgnored var isStoringContents = false
    /// About how much all tool calls weigh.
    @ObservationIgnored var toolCallWeight = 0
    /// The weight at which older contents go to disk next.
    @ObservationIgnored var nextStoringWeight = ChatSession.toolCallBudget
    /// What the views keep with the session so that it outlives them: the turn's clock and Find.
    @ObservationIgnored let viewState = ChatViewState()
    /// Links the file paths in replies. One per session, so its lookups are shared by every reply
    /// and survive the views. Nil for previews and for an agent on another machine, whose paths
    /// name nothing on this Mac, or worse, a different file.
    @ObservationIgnored private(set) lazy var pathLinker: MarkdownPathLinker? = configuration.flatMap {
        $0.folder.isRemote ? nil : MarkdownPathLinker(base: $0.folder.url)
    }
    /// The files an @ in the composer can mention. Nil only for a preview session that sets
    /// none, where the composer offers no files.
    @ObservationIgnored var fileIndex: WorktreeFileIndex?
    @ObservationIgnored var client: ACPClient?
    @ObservationIgnored var connection: ChatAgentConnection?
    /// Holds every agent this chat started until it exited, including the ones it already let go
    /// of, so `terminateNow()` still reaches them. Tests give a chat a registry of its own.
    @ObservationIgnored var agentProcesses = AgentProcessRegistry.shared
    /// Tells this chat's agents apart from other chats' in `agentProcesses`.
    @ObservationIgnored let agentProcessOwner = UUID()
    /// The transcript from before a `session/load` started replacing it, until the load settled.
    /// A load that is given up on puts it back.
    @ObservationIgnored var transcriptBeforeLoad: ChatTranscript?
    /// The inbox of the current client. Events drained from any other inbox belong to a client
    /// that was replaced by `retry()` and are dropped.
    @ObservationIgnored var inbox: EventInbox?
    @ObservationIgnored var closeReason: ACPCloseReason?
    @ObservationIgnored var authMethods: [AuthMethod] = []
    @ObservationIgnored public internal(set) var agentCapabilities = AgentCapabilities()
    /// What the connected agent offers, from its `initialize`; nil while no initialized agent is
    /// connected. Observed, unlike `agentCapabilities`, so `canListSessions` and the like update
    /// the views that read them.
    var connectedCapabilities: AgentCapabilities?
    /// What the latest launch started, for building a terminal sign-in from it.
    @ObservationIgnored var resolvedLaunch: ChatLaunch?
    /// Whether the latest launch put the agent in the app's sandbox. Observed, unlike
    /// `resolvedLaunch`, so the mode in the bar follows a relaunch under another boundary.
    public internal(set) var isBounded = false
    /// Set by `retry(afterSignIn: true)` until it is known whether the agent took the sign-in, so
    /// one that did not can say so instead of silently asking again.
    @ObservationIgnored var isCheckingSignIn = false
    @ObservationIgnored var pendingRetry: PendingRetry?
    /// The journal with the refusal of the prompt in `pendingRetry`. The next agent's knows nothing of it.
    @ObservationIgnored var refusalJournal: ACPJournal?
    /// The prompt of the running turn, kept so a sign-in can resend it.
    @ObservationIgnored var runningPrompt: RunningPrompt?
    /// Counts turns, so work for one turn can tell when a later one replaced it.
    @ObservationIgnored var turnCount = 0
    /// Set while the agent replies to a background task that ended. Reports a finished turn once the
    /// reply is over.
    @ObservationIgnored var followUpTask: Task<Void, Never>? {
        didSet {
            guard isReplyingUnprompted != (followUpTask != nil) else { return }
            if followUpTask != nil { followUpCount += 1 }
            isReplyingUnprompted = followUpTask != nil
        }
    }
    /// Counts replies without a prompt, to tell them apart.
    @ObservationIgnored var followUpCount = 0
    /// What `followUpTask` waits for.
    @ObservationIgnored var followUpWait = FollowUpWait.reply
    /// A task ended during this turn and there was no tool call since, so the agent hasn't seen it.
    @ObservationIgnored var hasUnseenEnd = false
    @ObservationIgnored var lastTurnEnd: Date?
    /// When the last reply without a prompt ended.
    @ObservationIgnored var lastFollowUpEnd: Date?
    /// Whether there was background work that output between turns could be a reply to.
    @ObservationIgnored var mayFollowUp = false
    /// Waits out `Timing.cancelGrace` after a cancel.
    @ObservationIgnored var cancelGraceTask: Task<Void, Never>?
    /// The running `launch`, which `cancelStart()` cancels.
    @ObservationIgnored var startTask: Task<Void, Never>?
    /// Bumped by every sign-in attempt and by `cancelStart()`, so an abandoned one is ignored.
    @ObservationIgnored var signInAttempt = 0
    /// The conversation a start is restoring, until it is open. A retry after a start that broke
    /// off in the middle restores it again rather than starting a new one.
    @ObservationIgnored var restoringID: String?
    /// Bumped by every launch; work from an older launch stops when it notices.
    @ObservationIgnored var generation = 0
    @ObservationIgnored var hasStarted = false
    @ObservationIgnored var isShuttingDown = false
    @ObservationIgnored var isReplayPending = false
    @ObservationIgnored var replayWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored var lastActivityReport: ContinuousClock.Instant?
    @ObservationIgnored var reportedTitle: String?
    @ObservationIgnored var reportedUsage: UsageUpdate?
    /// Counts the agent's requests of every kind, to queue them in the order they came.
    @ObservationIgnored var requestArrivals = 0
    @ObservationIgnored var elicitationWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored var nextElicitationWaiter = 0
    /// How often a time limit came and was put off, for a question that is open or a machine that was
    /// offline.
    @ObservationIgnored var heldDeadlines = 0
    /// Features left out of what `configuration.features` advertises, for an owner that cannot
    /// show them, such as an orchestrator run that nobody watches.
    @ObservationIgnored var withheldFeatures: ClientFeatures = []

    /// Counts how often the machine went away, for clocks that must not count that time.
    @ObservationIgnored var outages = 0
    @ObservationIgnored var reachabilityTask: Task<Void, Never>?
    /// The agent of an earlier run, until it is attached or given up.
    @ObservationIgnored var continuation: ChatContinuation?
    /// Where this chat's agent is recorded, for one that goes on without the app.
    @ObservationIgnored var journal: ACPJournal?
    /// Set while a recording is folded, see `ChatSession+Continuing.swift`.
    @ObservationIgnored var past: Past?
    @ObservationIgnored var pastWaiters: [CheckedContinuation<Void, Never>] = []
    /// Set while what the agent said when nobody was there is folded.
    @ObservationIgnored var catchUp: CatchUp?
    /// The app is quitting, and an agent that can goes on.
    @ObservationIgnored var isLeaving = false

    enum FollowUpWait {
        /// The rest of the reply.
        case reply
        /// A reply that may not come.
        case pickup
        /// A short pause after the reply ended.
        case settle
    }

    /// What to do once a sign-in succeeds.
    enum PendingRetry {
        case openSession(restoring: String?)
        case prompt([ContentBlock], QueuedPrompt?)
    }

    struct RunningPrompt {
        /// What the composer let go of. Nil when there was nothing to keep.
        var source: QueuedPrompt?
        /// Nil until the files in it are read, which is also when the client gets it.
        var blocks: [ContentBlock]?
        /// The client has it. Stopping the turn before that is up to whoever hands it over.
        var isSent = false
        /// It is where the agent runs. Until then an agent on another machine may never get it.
        var isDelivered = false
    }

    /// An agent on another machine isn't trusted with this Mac's memory.
    private static func newTranscript(for configuration: Configuration?) -> ChatTranscript {
        ChatTranscript(limits: configuration?.folder.isRemote == true ? .remote : nil)
    }

    func newTranscript() -> ChatTranscript { Self.newTranscript(for: configuration) }

    var clientLimits: ACPLimits { configuration?.folder.isRemote == true ? .remote : .local }

    /// Bytes of tool calls kept in memory. Most chats never have that much.
    nonisolated static let toolCallBudget = 32 << 20

    /// The newest notices are the ones that matter; an agent that keeps sending them must not
    /// bury the chat.
    static let maximumAgentNotices = 5

    /// At most one `.activity` per this interval; the owner only needs to know the agent is busy.
    static let activityInterval: Duration = .milliseconds(250)

    /// One prompt at a time: the protocol allows no second `session/prompt` while one runs.
    /// Typing ahead goes through `queuedPrompts` instead.
    static let acceptsPromptsWhileRunning = false

    public init(configuration: Configuration) {
        self.configuration = configuration
        agentName = configuration.agentName
        phase = .starting(.preparing)
        transcript = Self.newTranscript(for: configuration)
        fileIndex = WorktreeFileIndex(
            root: configuration.folder.url,
            list: configuration.listFiles
        )
    }

    /// A session with fixed content and no process, for previews. Actions do nothing.
    public init(
        previewAgentName agentName: String,
        phase: Phase,
        transcript: ChatTranscript = ChatTranscript(),
        permissionRequests: [ChatPermissionRequest] = [],
        elicitations: [ChatElicitation] = [],
        isTurnRunning: Bool = false,
        draft: String = "",
        agentInfo: Implementation? = nil
    ) {
        configuration = nil
        self.agentName = agentName
        self.phase = phase
        self.transcript = transcript
        self.permissionRequests = permissionRequests
        self.elicitations = elicitations
        self.isTurnRunning = isTurnRunning
        self.draft = draft
        self.agentInfo = agentInfo
        agentSessionID = "preview"
        isAgentSessionIDConfirmed = true
    }

    // MARK: Derived state

    /// Whether the agent is at work on a reply, asked for or not. `cancel()` stops either.
    public var isAgentReplying: Bool { isTurnRunning || isReplyingUnprompted }

    /// Whether `send()` would send now.
    public var canSend: Bool {
        canAcceptPrompt && hasDraft
    }

    /// Whether `send()` would queue the draft behind the running turn.
    public var canQueue: Bool {
        phase.isReady && client != nil && agentSessionID != nil && isTurnRunning && hasDraft
    }

    private var hasDraft: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    var canAcceptPrompt: Bool {
        phase.isReady && client != nil && agentSessionID != nil && (Self.acceptsPromptsWhileRunning || !isTurnRunning)
    }

    /// The agent's text from the newest agent message, for notifications and previews.
    public var lastAgentText: String? { transcript.lastAgentText }

    public var agentProcessID: Int32? {
        connection.flatMap { $0.hasExited() ? nil : $0.processID }
    }

    // MARK: Events

    func emit(_ events: [Event]) {
        guard !isShuttingDown, let onEvent else { return }
        for event in events { onEvent(event) }
    }

    func emit(_ event: Event) {
        emit([event])
    }

    func isCurrent(_ launch: Int) -> Bool {
        launch == generation && !isShuttingDown
    }
}
