import AgentKit
import ArchipelCore
import Foundation
import GitKit
import Observation

/// App-wide preferences, kept in UserDefaults. Per-project choices live on `Project` in the workspace file.
@Observable
final class AppSettings {
    enum Appearance: String, CaseIterable, Identifiable {
        case system, light, dark
        var id: Self { self }
    }

    /// The Dock and Finder icon. `system` is the real one from Archipel.icon, the only one macOS
    /// can draw dark, clear or tinted. The others are flat renders of the .icon files in AppIcons/.
    enum AppIcon: String, CaseIterable, Identifiable {
        case system, vali, blueprint, monochrome, neon, terminal, sunset, lagoon, midnight, paper
        var id: Self { self }

        var title: String {
            switch self {
            case .system: String(localized: "Auto")
            case .vali: "Vali"
            case .blueprint: String(localized: "Blueprint")
            case .monochrome: String(localized: "Mono")
            case .neon: String(localized: "Neon")
            case .terminal: String(localized: "Terminal")
            case .sunset: String(localized: "Sunset")
            case .lagoon: String(localized: "Lagoon")
            case .midnight: String(localized: "Midnight")
            case .paper: String(localized: "Paper")
            }
        }
    }

    /// How much room each project and worktree gets in the sidebar, like Xcode's navigator size.
    enum SidebarDensity: String, CaseIterable, Identifiable {
        case compact, comfortable, spacious
        var id: Self { self }

        var title: String {
            switch self {
            case .compact: String(localized: "Compact")
            case .comfortable: String(localized: "Comfortable")
            case .spacious: String(localized: "Spacious")
            }
        }
    }

    /// How split panes sit next to each other: flush with a hairline between them, or as rounded
    /// cards with a gap.
    enum PaneStyle: String, CaseIterable, Identifiable {
        case compact, comfortable
        var id: Self { self }

        var title: String {
            switch self {
            case .compact: String(localized: "Compact")
            case .comfortable: String(localized: "Comfortable")
            }
        }
    }

    /// How the status bar draws subscription usage.
    enum UsageDisplay: String, CaseIterable, Identifiable {
        case numbers, bars
        var id: Self { self }

        var title: String {
            switch self {
            case .numbers: String(localized: "Percentages")
            case .bars: String(localized: "Bars")
            }
        }
    }

    /// Whether a usage bar fills up as the limit is used, or empties as it is, like a battery.
    enum UsageBarFill: String, CaseIterable, Identifiable {
        case used, remaining
        var id: Self { self }

        var title: String {
            switch self {
            case .used: String(localized: "Used")
            case .remaining: String(localized: "Remaining")
            }
        }
    }

    /// The items of the status bar, in the order they stand in it.
    enum StatusBarItem: String, CaseIterable, Identifiable {
        case usage, model, context, agents, resources, stayAwake
        var id: Self { self }

        var title: String {
            switch self {
            case .usage: String(localized: "Usage limits")
            case .model: String(localized: "Model")
            case .context: String(localized: "Context & cache")
            case .agents: String(localized: "Agents")
            case .resources: String(localized: "Resources")
            case .stayAwake: String(localized: "Stay awake")
            }
        }

        /// Leading items report on your sessions, trailing ones on the app and the Mac.
        var isLeading: Bool { self == .usage || self == .model || self == .context }
    }

    /// Where a ⌘-clicked link opens. ⌘⌥-click picks the other one.
    enum LinkDestination: String, CaseIterable, Identifiable {
        case archipel, defaultApp
        var id: Self { self }

        var other: Self { self == .archipel ? .defaultApp : .archipel }
    }

    /// Who writes Smart Suggestions.
    enum SuggestionProvider: String, CaseIterable, Identifiable {
        case appleIntelligence, agentModel
        var id: Self { self }

        var title: String {
            switch self {
            case .appleIntelligence: "Apple Intelligence"
            case .agentModel: String(localized: "Agent Model")
            }
        }
    }

    /// The places Smart Suggestions can fill in, each with a switch of its own.
    enum SuggestionKind: String, CaseIterable, Identifiable {
        case branchNames, commitMessages, sessionTitles, notificationText
        var id: Self { self }

        var isOn: ReferenceWritableKeyPath<AppSettings, Bool> {
            switch self {
            case .branchNames: \.suggestsBranchNames
            case .commitMessages: \.suggestsCommitMessages
            case .sessionTitles: \.suggestsSessionTitles
            case .notificationText: \.suggestsNotificationText
            }
        }

        /// A banner goes out when the agent stops and cannot wait the seconds an agent model takes to
        /// start, so this kind is only written on the Mac.
        func isSupported(by provider: SuggestionProvider) -> Bool {
            self != .notificationText || provider == .appleIntelligence
        }
    }

    // MARK: General

    /// What ⌘T and the plain "new session" buttons start.
    var defaultAgentID: String {
        didSet { if !isSuggestingDefaultAgent { defaults.set(defaultAgentID, forKey: Key.defaultAgentID) } }
    }
    /// True once the user picked the default agent themselves. Until then it follows what is installed.
    var hasChosenDefaultAgent: Bool { defaults.string(forKey: Key.defaultAgentID) != nil }
    @ObservationIgnored private var isSuggestingDefaultAgent = false

    /// Makes `id` the default without recording it as the user's choice, so the suggestion can
    /// still change when another agent is installed. Ignored once the user has chosen.
    func suggestDefaultAgent(_ id: String) {
        guard !hasChosenDefaultAgent, defaultAgentID != id else { return }
        isSuggestingDefaultAgent = true
        defaultAgentID = id
        isSuggestingDefaultAgent = false
    }
    /// Root for new worktrees of projects without a folder of their own: `<root>/<project>/<branch>`.
    var worktreesRoot: URL { didSet { defaults.set(worktreesRoot.path, forKey: Key.worktreesRoot) } }
    /// Prepended to the name typed for a new branch, e.g. `alex/`.
    var branchPrefix: String { didSet { defaults.set(branchPrefix, forKey: Key.branchPrefix) } }
    /// Set once the welcome has been walked through, so emptying the workspace later goes straight
    /// to its last step instead of the whole tour.
    var hasSeenWelcome: Bool { didSet { defaults.set(hasSeenWelcome, forKey: Key.hasSeenWelcome) } }
    var confirmsQuitWhileWorking: Bool { didSet { defaults.set(confirmsQuitWhileWorking, forKey: Key.confirmsQuitWhileWorking) } }
    /// Background `git fetch` per project, so behind counts and Pull reflect the remote.
    var fetchesAutomatically: Bool { didSet { defaults.set(fetchesAutomatically, forKey: Key.fetchesAutomatically) } }
    /// Bundle identifier of the editor "Open in Editor" uses. nil picks the first installed one of `ExternalEditor.known`.
    var externalEditorBundleID: String? { didSet { defaults.set(externalEditorBundleID, forKey: Key.externalEditorBundleID) } }
    /// Files ⌘-clicked in a terminal.
    var fileLinkDestination: LinkDestination { didSet { defaults.set(fileLinkDestination.rawValue, forKey: Key.fileLinkDestination) } }
    /// Web links ⌘-clicked in a terminal, and the dev server pill.
    var webLinkDestination: LinkDestination { didSet { defaults.set(webLinkDestination.rawValue, forKey: Key.webLinkDestination) } }
    /// Whether the `archipel` command can reach the app. Off stops the control socket and leaves the
    /// command out of sessions started from then on; see `AppModel.setCommandLineTool(enabled:)`.
    var commandLineToolEnabled: Bool { didSet { defaults.set(commandLineToolEnabled, forKey: Key.commandLineToolEnabled) } }

    // MARK: Appearance

    var appearance: Appearance { didSet { defaults.set(appearance.rawValue, forKey: Key.appearance) } }
    var appIcon: AppIcon { didSet { defaults.set(appIcon.rawValue, forKey: Key.appIcon) } }
    var sidebarDensity: SidebarDensity { didSet { defaults.set(sidebarDensity.rawValue, forKey: Key.sidebarDensity) } }
    var paneStyle: PaneStyle { didSet { defaults.set(paneStyle.rawValue, forKey: Key.paneStyle) } }
    var showsGitStatusInSidebar: Bool { didSet { defaults.set(showsGitStatusInSidebar, forKey: Key.showsGitStatusInSidebar) } }
    /// Whether `gh` is asked at all: about pull requests, issues and the repositories to clone.
    var showsPullRequests: Bool { didSet { defaults.set(showsPullRequests, forKey: Key.showsPullRequests) } }
    /// Only whether the sidebar's rows show them.
    var showsPullRequestsInSidebar: Bool { didSet { defaults.set(showsPullRequestsInSidebar, forKey: Key.showsPullRequestsInSidebar) } }
    var showsAgentMessagesInSidebar: Bool { didSet { defaults.set(showsAgentMessagesInSidebar, forKey: Key.showsAgentMessagesInSidebar) } }
    var usageDisplay: UsageDisplay { didSet { defaults.set(usageDisplay.rawValue, forKey: Key.usageDisplay) } }
    var usageBarFill: UsageBarFill { didSet { defaults.set(usageBarFill.rawValue, forKey: Key.usageBarFill) } }
    /// Hidden rather than shown, so an item added in a later version turns up without the user
    /// having to find it in Settings.
    var hiddenStatusBarItems: Set<StatusBarItem> {
        didSet {
            let stored = hiddenStatusBarItems.map(\.rawValue) + unknownHiddenStatusBarItems
            defaults.set(stored.sorted(), forKey: Key.hiddenStatusBarItems)
        }
    }
    /// Items a newer version hid that this one does not know. Written back as they were, so going
    /// back and forth between versions does not bring them back.
    @ObservationIgnored private var unknownHiddenStatusBarItems: [String] = []

    func shows(_ item: StatusBarItem) -> Bool { !hiddenStatusBarItems.contains(item) }

    func toggle(_ item: StatusBarItem) {
        if shows(item) { hiddenStatusBarItems.insert(item) } else { hiddenStatusBarItems.remove(item) }
    }

    // MARK: Notifications

    var notifiesWhenAttentionNeeded: Bool { didSet { defaults.set(notifiesWhenAttentionNeeded, forKey: Key.notifiesWhenAttentionNeeded) } }
    var notifiesWhenFinished: Bool { didSet { defaults.set(notifiesWhenFinished, forKey: Key.notifiesWhenFinished) } }
    var notifiesWhenExited: Bool { didSet { defaults.set(notifiesWhenExited, forKey: Key.notifiesWhenExited) } }
    var playsNotificationSound: Bool { didSet { defaults.set(playsNotificationSound, forKey: Key.playsNotificationSound) } }
    var showsDockBadge: Bool { didSet { defaults.set(showsDockBadge, forKey: Key.showsDockBadge) } }
    var bouncesDockForAttention: Bool { didSet { defaults.set(bouncesDockForAttention, forKey: Key.bouncesDockForAttention) } }
    var showsMenuBarExtra: Bool { didSet { defaults.set(showsMenuBarExtra, forKey: Key.showsMenuBarExtra) } }
    /// Banners for a session you are not looking at are redundant while Archipel itself is frontmost.
    var suppressesNotificationsWhileActive: Bool {
        didSet { defaults.set(suppressesNotificationsWhileActive, forKey: Key.suppressesNotificationsWhileActive) }
    }
    /// Banners and sounds wait while the screen is shared, then arrive as one summary.
    var holdsNotificationsWhileSharingScreen: Bool {
        didSet { defaults.set(holdsNotificationsWhileSharingScreen, forKey: Key.holdsNotificationsWhileSharingScreen) }
    }

    // MARK: Agent hooks

    /// Per agent id, whether Archipel's hook entries go into the user's own config of the agent so
    /// one started by hand in a shell tab reports its status (`AgentAdapter.userSettingsHooks`).
    /// Off until the user asks, since it edits a file they own.
    private(set) var userHooksEnabled: [String: Bool]
    /// Per agent id, the settings file those entries were written to. Where it is can depend on a
    /// variable read from a login shell, which can time out, so checks and removal use this path
    /// instead of guessing again.
    private(set) var userHooksFilePaths: [String: String]
    /// Per agent id, the `AgentAdapter.hookTrustToken(link:)` the agent's latest sessions reported
    /// through, which means the user trusts it. A different token (the path changed) has to be
    /// trusted again, and it is cleared when a session finishes a turn without its hooks: the trust
    /// was taken back.
    private(set) var trustedHookTokens: [String: String]

    func userHooksEnabled(for agentID: String) -> Bool {
        userHooksEnabled[agentID] ?? false
    }

    func setUserHooksEnabled(_ enabled: Bool, for agentID: String) {
        userHooksEnabled[agentID] = enabled
        defaults.set(enabled, forKey: Key.userHooksEnabled(agentID))
    }

    func userHooksFilePath(for agentID: String) -> String? {
        userHooksFilePaths[agentID]
    }

    func setUserHooksFilePath(_ path: String?, for agentID: String) {
        userHooksFilePaths[agentID] = path
        defaults.set(path, forKey: Key.userHooksFilePath(agentID))
    }

    func trustedHookToken(for agentID: String) -> String? {
        trustedHookTokens[agentID]
    }

    func setTrustedHookToken(_ token: String?, for agentID: String) {
        trustedHookTokens[agentID] = token
        defaults.set(token, forKey: Key.trustedHookToken(agentID))
    }

    // MARK: Live Activity

    /// Off, Archipel does not talk to ActivityKit at all. Before macOS 27.3 it does nothing either way.
    var liveActivityEnabled: Bool {
        didSet { defaults.set(liveActivityEnabled, forKey: Key.liveActivityEnabled) }
    }

    // MARK: Orchestrator

    /// Experimental, so off unless turned on. Off only hides the ways to start a run. Runs that
    /// are already in tabs keep working.
    var orchestratorEnabled: Bool {
        didSet { defaults.set(orchestratorEnabled, forKey: Key.orchestratorEnabled) }
    }

    /// What a new run starts with. Each can be changed for the run in its tab.
    var orchestratorEffort: RunEffort {
        didSet { defaults.set(orchestratorEffort.rawValue, forKey: Key.orchestratorEffort) }
    }

    var orchestratorAutonomy: RunAutonomy {
        didSet { defaults.set(orchestratorAutonomy.rawValue, forKey: Key.orchestratorAutonomy) }
    }

    var orchestratorRequiresPlanApproval: Bool {
        didSet { defaults.set(orchestratorRequiresPlanApproval, forKey: Key.orchestratorRequiresPlanApproval) }
    }

    var orchestratorCheckpointMode: CheckpointMode {
        didSet { defaults.set(orchestratorCheckpointMode.rawValue, forKey: Key.orchestratorCheckpointMode) }
    }

    /// Whether the agents of a run get the servers from MCP Servers settings. Off by default: a run
    /// works unattended, so reaching external systems has to be a choice.
    var orchestratorUsesMCPServers: Bool {
        didSet { defaults.set(orchestratorUsesMCPServers, forKey: Key.orchestratorUsesMCPServers) }
    }

    /// The agent of each role, by role name. A role without an entry, or whose agent is no longer
    /// available, gets the default agent.
    var orchestratorRoleAgents: [String: String] {
        didSet { defaults.set(orchestratorRoleAgents, forKey: Key.orchestratorRoleAgents) }
    }

    /// Which model and thinking level each effort level means, per agent.
    var orchestratorEffortProfile: RunEffortProfile {
        didSet { defaults.set(try? JSONEncoder().encode(orchestratorEffortProfile), forKey: Key.orchestratorEffortProfile) }
    }

    // MARK: Smart Suggestions

    var suggestionsEnabled: Bool {
        didSet { defaults.set(suggestionsEnabled, forKey: Key.suggestionsEnabled) }
    }

    var suggestionsProvider: SuggestionProvider {
        didSet { defaults.set(suggestionsProvider.rawValue, forKey: Key.suggestionsProvider) }
    }

    /// The agent whose model writes suggestions with `.agentModel`. Nil, or an agent no longer
    /// available, means the default agent.
    var suggestionsAgentID: String? {
        didSet { defaults.set(suggestionsAgentID, forKey: Key.suggestionsAgentID) }
    }

    /// The model of that agent, as `CatalogPicker` stores it. Nil is the agent's own default.
    var suggestionsModel: String? {
        didSet { defaults.set(suggestionsModel, forKey: Key.suggestionsModel) }
    }

    var suggestsBranchNames: Bool {
        didSet { defaults.set(suggestsBranchNames, forKey: Key.suggestsBranchNames) }
    }

    var suggestsCommitMessages: Bool {
        didSet { defaults.set(suggestsCommitMessages, forKey: Key.suggestsCommitMessages) }
    }

    var suggestsSessionTitles: Bool {
        didSet { defaults.set(suggestsSessionTitles, forKey: Key.suggestsSessionTitles) }
    }

    var suggestsNotificationText: Bool {
        didSet { defaults.set(suggestsNotificationText, forKey: Key.suggestsNotificationText) }
    }

    /// Everything that decides whether suggestions can come, so a view showing why they cannot knows
    /// when to ask again.
    struct SuggestionsAvailabilityKey: Hashable {
        var isEnabled: Bool
        var provider: SuggestionProvider
        var agentID: String?
        var model: String?
    }

    var suggestionsAvailabilityKey: SuggestionsAvailabilityKey {
        SuggestionsAvailabilityKey(isEnabled: suggestionsEnabled, provider: suggestionsProvider,
                                   agentID: suggestionsAgentID, model: suggestionsModel)
    }

    /// Whether `kind` is to be suggested: the feature is on, so is the kind's own switch, and the
    /// chosen provider can write it.
    func suggests(_ kind: SuggestionKind) -> Bool {
        suggestionsEnabled && self[keyPath: kind.isOn] && kind.isSupported(by: suggestionsProvider)
    }

    // MARK: Worktree Boundaries

    /// Experimental, so off unless turned on. Off means every process runs with full access, as
    /// before boundaries existed; the boundaries chosen for islands, projects and sessions stay
    /// stored, so turning it on again brings them back. See `AppModel.boundary(of:in:)`.
    var worktreeBoundariesEnabled: Bool {
        didSet { defaults.set(worktreeBoundariesEnabled, forKey: Key.worktreeBoundariesEnabled) }
    }

    // MARK: Remote Machines

    /// Experimental, so off unless turned on. Off means nothing connects anywhere; the machines
    /// stay in the list. Set it through `AppModel.setRemoteMachines(enabled:)`.
    var remoteMachinesEnabled: Bool {
        didSet { defaults.set(remoteMachinesEnabled, forKey: Key.remoteMachinesEnabled) }
    }

    // MARK: Pull Request Fixes

    /// On by default, unlike the other features: sending failing checks to an agent was there before
    /// it could be turned off, and an update shouldn't take it away.
    var pullRequestFixesEnabled: Bool {
        didSet { defaults.set(pullRequestFixesEnabled, forKey: Key.pullRequestFixesEnabled) }
    }

    /// Added to the end of every prompt that sends failing checks. Empty adds nothing.
    var fixChecksInstructions: String {
        didSet { defaults.set(fixChecksInstructions, forKey: Key.fixChecksInstructions) }
    }

    /// How the agent is told to bring the branch up to date with its base.
    var resolveConflictsStrategy: ConflictPrompt.Strategy {
        didSet { defaults.set(resolveConflictsStrategy.rawValue, forKey: Key.resolveConflictsStrategy) }
    }

    /// Added to the end of every prompt that sends conflicts. Empty adds nothing.
    var resolveConflictsInstructions: String {
        didSet { defaults.set(resolveConflictsInstructions, forKey: Key.resolveConflictsInstructions) }
    }

    // MARK: Agents

    /// Named argument sets for File > New Session with Preset, in the user's order.
    var launchPresets: [LaunchPreset] {
        didSet {
            defaults.set(try? JSONEncoder().encode(launchPresets), forKey: Key.launchPresets)
            // Deleting the default preset leaves the agent without one rather than pointing at nothing.
            let ids = Set(launchPresets.map(\.id))
            if defaultPresetIDs.values.contains(where: { !ids.contains($0) }) {
                defaultPresetIDs = defaultPresetIDs.filter { ids.contains($0.value) }
            }
        }
    }

    /// The preset New Session (⌘T) uses, per agent id. An agent without one starts with no extra
    /// arguments.
    private(set) var defaultPresetIDs: [String: UUID] {
        didSet { defaults.set(defaultPresetIDs.mapValues(\.uuidString), forKey: Key.defaultPresetIDs) }
    }

    func defaultPreset(for agentID: String) -> LaunchPreset? {
        guard let id = defaultPresetIDs[agentID] else { return nil }
        return launchPresets.first { $0.id == id }
    }

    /// Nil clears the agent's default.
    func setDefaultPreset(_ id: LaunchPreset.ID?, for agentID: String) {
        defaultPresetIDs[agentID] = id
    }

    /// The default preset's arguments for an agent, already split into words.
    func extraArguments(for agentID: String) -> [String] {
        ArgumentSplitter.split(defaultPreset(for: agentID)?.arguments ?? "")
    }

    /// Per agent id. An agent without an entry uses the defaults, so a newly added agent shows up
    /// enabled. Entries for ids this version does not know stay in place for the version that does.
    private(set) var agentPreferences: [String: AgentPreferences] {
        didSet { defaults.set(try? JSONEncoder().encode(agentPreferences), forKey: Key.agentPreferences) }
    }

    func isEnabled(_ agentID: String) -> Bool {
        agentPreferences[agentID]?.isEnabled ?? true
    }

    /// Stores the switch as asked. Keeping one agent enabled and moving the default away from a
    /// disabled one is up to `AppModel.setEnabled(_:for:)`, which knows the registry.
    func setEnabled(_ enabled: Bool, for agentID: String) {
        agentPreferences[agentID, default: AgentPreferences()].isEnabled = enabled
    }

    /// The executable the user chose for an agent instead of the one found on the PATH.
    func executablePath(for agentID: String) -> String? {
        agentPreferences[agentID]?.executablePath
    }

    /// Nil goes back to looking the agent up on the PATH.
    func setExecutablePath(_ path: String?, for agentID: String) {
        agentPreferences[agentID, default: AgentPreferences()].executablePath = path.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Whether new sessions of an agent start as a terminal or as a chat.
    func interface(for agentID: String) -> SessionInterface {
        agentPreferences[agentID]?.interface ?? .terminal
    }

    func setInterface(_ interface: SessionInterface, for agentID: String) {
        agentPreferences[agentID, default: AgentPreferences()].interface = interface
    }

    static let standardWorktreesRoot = URL.homeDirectory.appending(path: ".archipel/worktrees", directoryHint: .isDirectory)

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func bool(_ key: String, _ fallback: Bool) -> Bool {
            defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
        }
        defaultAgentID = defaults.string(forKey: Key.defaultAgentID) ?? "claude"
        worktreesRoot = defaults.string(forKey: Key.worktreesRoot)
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.standardWorktreesRoot
        branchPrefix = defaults.string(forKey: Key.branchPrefix) ?? ""
        hasSeenWelcome = bool(Key.hasSeenWelcome, false)
        confirmsQuitWhileWorking = bool(Key.confirmsQuitWhileWorking, true)
        fetchesAutomatically = bool(Key.fetchesAutomatically, true)
        externalEditorBundleID = defaults.string(forKey: Key.externalEditorBundleID)
        fileLinkDestination = defaults.string(forKey: Key.fileLinkDestination).flatMap(LinkDestination.init) ?? .archipel
        // The browser stays the default for web links: it has the user's logins and extensions.
        webLinkDestination = defaults.string(forKey: Key.webLinkDestination).flatMap(LinkDestination.init) ?? .defaultApp
        commandLineToolEnabled = bool(Key.commandLineToolEnabled, true)
        appearance = defaults.string(forKey: Key.appearance).flatMap(Appearance.init) ?? .system
        appIcon = defaults.string(forKey: Key.appIcon).flatMap(AppIcon.init) ?? .system
        sidebarDensity = defaults.string(forKey: Key.sidebarDensity).flatMap(SidebarDensity.init) ?? .comfortable
        paneStyle = defaults.string(forKey: Key.paneStyle).flatMap(PaneStyle.init) ?? .comfortable
        showsGitStatusInSidebar = bool(Key.showsGitStatusInSidebar, true)
        showsPullRequests = bool(Key.showsPullRequests, true)
        showsPullRequestsInSidebar = bool(Key.showsPullRequestsInSidebar, true)
        showsAgentMessagesInSidebar = bool(Key.showsAgentMessagesInSidebar, true)
        usageDisplay = defaults.string(forKey: Key.usageDisplay).flatMap(UsageDisplay.init) ?? .numbers
        usageBarFill = defaults.string(forKey: Key.usageBarFill).flatMap(UsageBarFill.init) ?? .used
        let hidden = defaults.stringArray(forKey: Key.hiddenStatusBarItems) ?? []
        var hiddenItems = Set(hidden.compactMap(StatusBarItem.init))
        let unknownHidden = hidden.filter { StatusBarItem(rawValue: $0) == nil }
        // The model lives in the context item, so anyone who hid that item shouldn't get it back
        // just for the model. Only once, so turning the model on later sticks.
        if !defaults.bool(forKey: Key.migratedModelStatusBarItem) {
            defaults.set(true, forKey: Key.migratedModelStatusBarItem)
            if hiddenItems.contains(.context) {
                hiddenItems.insert(.model)
                defaults.set((hiddenItems.map(\.rawValue) + unknownHidden).sorted(), forKey: Key.hiddenStatusBarItems)
            }
        }
        hiddenStatusBarItems = hiddenItems
        unknownHiddenStatusBarItems = unknownHidden
        notifiesWhenAttentionNeeded = bool(Key.notifiesWhenAttentionNeeded, true)
        notifiesWhenFinished = bool(Key.notifiesWhenFinished, true)
        notifiesWhenExited = bool(Key.notifiesWhenExited, true)
        playsNotificationSound = bool(Key.playsNotificationSound, true)
        showsDockBadge = bool(Key.showsDockBadge, true)
        bouncesDockForAttention = bool(Key.bouncesDockForAttention, false)
        // Read for the agents this version knows. Values of others stay in the defaults untouched.
        let agentIDs = AgentRegistry.builtIn.adapters.map(\.id)
        userHooksEnabled = Dictionary(uniqueKeysWithValues: agentIDs.map { ($0, bool(Key.userHooksEnabled($0), false)) })
        userHooksFilePaths = Dictionary(uniqueKeysWithValues: agentIDs.compactMap { id in
            defaults.string(forKey: Key.userHooksFilePath(id)).map { (id, $0) }
        })
        trustedHookTokens = Dictionary(uniqueKeysWithValues: agentIDs.compactMap { id in
            defaults.string(forKey: Key.trustedHookToken(id)).map { (id, $0) }
        })
        showsMenuBarExtra = bool(Key.showsMenuBarExtra, true)
        suppressesNotificationsWhileActive = bool(Key.suppressesNotificationsWhileActive, false)
        holdsNotificationsWhileSharingScreen = bool(Key.holdsNotificationsWhileSharingScreen, true)
        agentPreferences = defaults.data(forKey: Key.agentPreferences).map(AgentPreferences.decodeAll(from:)) ?? [:]
        liveActivityEnabled = bool(Key.liveActivityEnabled, true)
        // Seeded only while the key is missing, so a list the user emptied stays empty. Data that
        // no longer decodes also falls back to the defaults rather than losing the menu.
        orchestratorEnabled = bool(Key.orchestratorEnabled, false)
        orchestratorEffort = defaults.string(forKey: Key.orchestratorEffort).flatMap(RunEffort.init(rawValue:)) ?? .balanced
        orchestratorAutonomy = defaults.string(forKey: Key.orchestratorAutonomy).flatMap(RunAutonomy.init(rawValue:)) ?? .handsOff
        orchestratorRequiresPlanApproval = defaults.object(forKey: Key.orchestratorRequiresPlanApproval) as? Bool ?? true
        orchestratorCheckpointMode = defaults.string(forKey: Key.orchestratorCheckpointMode).flatMap(CheckpointMode.init(rawValue:)) ?? .snapshots
        orchestratorUsesMCPServers = bool(Key.orchestratorUsesMCPServers, false)
        orchestratorRoleAgents = defaults.dictionary(forKey: Key.orchestratorRoleAgents) as? [String: String] ?? [:]
        orchestratorEffortProfile = defaults.data(forKey: Key.orchestratorEffortProfile)
            .flatMap { try? JSONDecoder().decode(RunEffortProfile.self, from: $0) } ?? .builtIn
        suggestionsEnabled = bool(Key.suggestionsEnabled, false)
        suggestionsProvider = defaults.string(forKey: Key.suggestionsProvider).flatMap(SuggestionProvider.init) ?? .appleIntelligence
        suggestionsAgentID = defaults.string(forKey: Key.suggestionsAgentID)
        suggestionsModel = defaults.string(forKey: Key.suggestionsModel)
        suggestsBranchNames = bool(Key.suggestsBranchNames, true)
        suggestsCommitMessages = bool(Key.suggestsCommitMessages, true)
        suggestsSessionTitles = bool(Key.suggestsSessionTitles, true)
        suggestsNotificationText = bool(Key.suggestsNotificationText, true)
        pullRequestFixesEnabled = bool(Key.pullRequestFixesEnabled, true)
        worktreeBoundariesEnabled = bool(Key.worktreeBoundariesEnabled, false)
        remoteMachinesEnabled = bool(Key.remoteMachinesEnabled, false)
        fixChecksInstructions = defaults.string(forKey: Key.fixChecksInstructions) ?? ""
        resolveConflictsStrategy = defaults.string(forKey: Key.resolveConflictsStrategy).flatMap(ConflictPrompt.Strategy.init) ?? .merge
        resolveConflictsInstructions = defaults.string(forKey: Key.resolveConflictsInstructions) ?? ""
        let presets = defaults.data(forKey: Key.launchPresets)
            .flatMap { try? JSONDecoder().decode([LaunchPreset].self, from: $0) } ?? LaunchPreset.defaults
        if let stored = defaults.dictionary(forKey: Key.defaultPresetIDs) as? [String: String] {
            launchPresets = presets
            defaultPresetIDs = stored.compactMapValues(UUID.init(uuidString:))
        } else {
            // First launch since presets replaced the "Extra arguments" field. Writing the new key
            // here makes this run only once.
            let old = defaults.dictionary(forKey: Key.agentArguments) as? [String: String] ?? [:]
            let migrated = LaunchPreset.migrating(extraArguments: old, into: presets)
            launchPresets = migrated.presets
            defaultPresetIDs = migrated.defaultIDs
            if !old.isEmpty { defaults.set(try? JSONEncoder().encode(launchPresets), forKey: Key.launchPresets) }
            defaults.set(defaultPresetIDs.mapValues(\.uuidString), forKey: Key.defaultPresetIDs)
            defaults.removeObject(forKey: Key.agentArguments)
        }
    }

    private enum Key {
        static let defaultAgentID = "settings.defaultAgentID"
        static let worktreesRoot = "settings.worktreesRoot"
        static let branchPrefix = "settings.branchPrefix"
        static let hasSeenWelcome = "settings.hasSeenWelcome"
        static let confirmsQuitWhileWorking = "settings.confirmsQuitWhileWorking"
        static let fetchesAutomatically = "settings.fetchesAutomatically"
        static let externalEditorBundleID = "settings.externalEditorBundleID"
        static let fileLinkDestination = "settings.fileLinkDestination"
        static let webLinkDestination = "settings.webLinkDestination"
        static let commandLineToolEnabled = "settings.commandLineToolEnabled"
        static let appearance = "settings.appearance"
        static let appIcon = "settings.appIcon"
        static let sidebarDensity = "settings.sidebarDensity"
        static let paneStyle = "settings.paneStyle"
        static let showsGitStatusInSidebar = "settings.showsGitStatusInSidebar"
        static let showsPullRequests = "settings.showsPullRequests"
        static let showsPullRequestsInSidebar = "settings.showsPullRequestsInSidebar"
        static let showsAgentMessagesInSidebar = "settings.showsAgentMessagesInSidebar"
        static let usageDisplay = "settings.usageDisplay"
        static let usageBarFill = "settings.usageBarFill"
        static let hiddenStatusBarItems = "settings.hiddenStatusBarItems"
        static let migratedModelStatusBarItem = "settings.migratedModelStatusBarItem"
        static let notifiesWhenAttentionNeeded = "settings.notifiesWhenAttentionNeeded"
        static let notifiesWhenFinished = "settings.notifiesWhenFinished"
        static let notifiesWhenExited = "settings.notifiesWhenExited"
        static let playsNotificationSound = "settings.playsNotificationSound"
        static let bouncesDockForAttention = "settings.bouncesDockForAttention"
        static let showsDockBadge = "settings.showsDockBadge"
        // These keys are spelled like the ones the values were first stored under, when only one
        // agent had them: "settings.claudeUserHooksEnabled", "settings.claudeUserHooksFilePath" and
        // "settings.codexHooksTrustedCommand". Keep the pattern, or existing users lose them.
        static func userHooksEnabled(_ agentID: String) -> String { "settings.\(agentID)UserHooksEnabled" }
        static func userHooksFilePath(_ agentID: String) -> String { "settings.\(agentID)UserHooksFilePath" }
        static func trustedHookToken(_ agentID: String) -> String { "settings.\(agentID)HooksTrustedCommand" }
        static let showsMenuBarExtra = "settings.showsMenuBarExtra"
        static let suppressesNotificationsWhileActive = "settings.suppressesNotificationsWhileActive"
        static let holdsNotificationsWhileSharingScreen = "settings.holdsNotificationsWhileSharingScreen"
        static let agentArguments = "settings.agentArguments"
        static let launchPresets = "settings.launchPresets"
        static let defaultPresetIDs = "settings.defaultPresetIDs"
        static let agentPreferences = "settings.agentPreferences"
        static let liveActivityEnabled = "settings.liveActivity.enabled"
        static let orchestratorEnabled = "settings.orchestrator.enabled"
        static let orchestratorEffort = "settings.orchestrator.effort"
        static let orchestratorAutonomy = "settings.orchestrator.autonomy"
        static let orchestratorRequiresPlanApproval = "settings.orchestrator.requiresPlanApproval"
        static let orchestratorCheckpointMode = "settings.orchestrator.checkpointMode"
        static let orchestratorUsesMCPServers = "settings.orchestrator.usesMCPServers"
        static let orchestratorRoleAgents = "settings.orchestrator.roleAgents"
        static let orchestratorEffortProfile = "settings.orchestrator.effortProfile"
        static let suggestionsEnabled = "settings.suggestions.enabled"
        static let suggestionsProvider = "settings.suggestions.provider"
        static let suggestionsAgentID = "settings.suggestions.agent"
        static let suggestionsModel = "settings.suggestions.model"
        static let suggestsBranchNames = "settings.suggestions.branchNames"
        static let suggestsCommitMessages = "settings.suggestions.commitMessages"
        static let suggestsSessionTitles = "settings.suggestions.sessionTitles"
        static let suggestsNotificationText = "settings.suggestions.notificationText"
        /// Named for failing checks alone, as the feature once was. Kept so that whoever turned it
        /// off finds it still off.
        static let pullRequestFixesEnabled = "settings.fixChecks.enabled"
        static let fixChecksInstructions = "settings.fixChecks.instructions"
        static let worktreeBoundariesEnabled = "settings.worktreeBoundaries.enabled"
        static let remoteMachinesEnabled = "settings.remoteMachines.enabled"
        static let resolveConflictsStrategy = "settings.resolveConflicts.strategy"
        static let resolveConflictsInstructions = "settings.resolveConflicts.instructions"
    }
}

/// What the user set for one agent in Settings > Agents.
struct AgentPreferences: Codable, Equatable {
    /// Whether New Session menus, buttons and the palette offer the agent. Sessions that already
    /// exist keep running and resuming either way.
    var isEnabled = true
    /// Nil finds the agent on the login PATH.
    var executablePath: String?
    /// What a new session of the agent starts as.
    var interface: SessionInterface = .terminal

    init(isEnabled: Bool = true, executablePath: String? = nil, interface: SessionInterface = .terminal) {
        self.isEnabled = isEnabled
        self.executablePath = executablePath
        self.interface = interface
    }

    /// Each field falls back on its own, so a value of the wrong type or a field written by a newer
    /// version does not throw the whole entry away.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? true
        executablePath = (try? container.decodeIfPresent(String.self, forKey: .executablePath)) ?? nil
        // A string, so an interface from a later version falls back to the terminal.
        interface = ((try? container.decodeIfPresent(String.self, forKey: .interface)) ?? nil)
            .flatMap(SessionInterface.init(rawValue:)) ?? .terminal
    }

    /// Decodes the stored dictionary entry by entry: one broken entry costs only that agent its
    /// preferences, and data that is not a dictionary at all means defaults for everyone.
    static func decodeAll(from data: Data) -> [String: AgentPreferences] {
        let entries = (try? JSONDecoder().decode([String: Lenient].self, from: data)) ?? [:]
        return entries.compactMapValues(\.value)
    }

    private struct Lenient: Decodable {
        let value: AgentPreferences?
        init(from decoder: any Decoder) throws {
            value = try? AgentPreferences(from: decoder)
        }
    }
}
