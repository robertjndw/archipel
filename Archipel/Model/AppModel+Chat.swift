import ACPKit
import AgentKit
import AppKit
import ArchipelCore
import ChatUI
import EditorUI
import RemoteFolderKit
import Synchronization
import TerminalKit

/// Where chat agents come from: the registry index and the adapters installed from it. One of each
/// for the whole app, so two chats starting the same agent share one download.
struct ChatAgentSources {
    let registry: ACPRegistryStore
    let installer: ACPInstaller
    /// The same for the machines agents run on.
    let remoteInstaller: ACPRemoteInstaller

    /// `ARCHIPEL_ACP_REGISTRY` replaces the registry's address, so UI tests can serve a `file://`
    /// index with stub agents instead of reaching the network. Never in a release build: whoever
    /// sets the variable would decide what the app downloads and runs.
    init(supportDirectory support: URL) {
        #if DEBUG || UITESTS
        let override = ProcessInfo.processInfo.environment["ARCHIPEL_ACP_REGISTRY"].flatMap(URL.init(string:))
        #else
        let override: URL? = nil
        #endif
        registry = ACPRegistryStore(
            cacheDirectory: support.appending(path: "acp-registry", directoryHint: .isDirectory),
            indexURL: override ?? ACPRegistryStore.defaultIndexURL
        )
        installer = ACPInstaller(root: support.appending(path: "acp-agents", directoryHint: .isDirectory))
        remoteInstaller = ACPRemoteInstaller(downloads: installer)
    }
}

struct ChatAdapterPlace: Hashable {
    var agentID: String
    /// Nil for this Mac.
    var machine: UUID?
}

/// Sessions shown as a chat over the Agent Client Protocol instead of in a terminal. The chat reports
/// the same `AgentEvent`s hooks do, so status, notifications and attention need nothing of their own.
extension AppModel {
    static let chatClientInfo = Implementation(
        name: "archipel",
        title: "Archipel",
        version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    )

    // MARK: Launching

    /// The chat half of `ensureRunning`, which has already marked the session as launched and counted
    /// this launch as `launch`.
    func launchChat(_ id: Session.ID, adapter: any AgentAdapter, in worktree: Worktree, launch: Int?) {
        guard chatAgents != nil, let support = adapter.acp else { return }
        SidebarTips.chatOpened()
        Task { [self] in
            let path = await loginPATH.value
            let exported = await LoginEnvironment.exported.value ?? [:]
            await waitForStoppingChat(of: id)
            // The same checks as a terminal launch. Nothing is awaited between them and storing the
            // chat, so a launch that went stale meanwhile never gets as far as starting a process.
            guard launch == live(id)?.launchGeneration, chat(of: id) == nil, terminal(of: id) == nil,
                  let session = workspace.session(id: id)
            else { return }
            guard FileManager.default.fileExists(atPath: worktree.path.path) else {
                ensureLive(id).process.launchFailure = String(localized: "The folder \(worktree.path.path) no longer exists.")
                apply(.processExited(code: 1), to: id)
                return
            }
            let chosen = settings.executablePath(for: adapter.id).map { Self.locateExecutable(adapter, override: $0, inPATH: path) }
            // A chosen CLI that is gone is only a problem when the chat runs it. Codex's adapter
            // brings its own, and an agent missing from the PATH is for the launcher to explain.
            if let file = chosen?.unusableChosenPath, ChatOpener.runsUsersCLI(support) {
                ensureLive(id).process.launchFailure = String(localized: "The \(adapter.displayName) executable chosen in Settings, \(file), is missing or can't be run.")
                apply(.processExited(code: 127), to: id)
                return
            }
            guard let launcher = chatLauncher(for: adapter, inPATH: path, exported: exported, forSession: true) else { return }
            let purpose = ChatOpener.Purpose.conversation(
                folder: ChatHistory.agentFolder(worktree.path.path(percentEncoded: false)),
                resuming: session.agentSessionID,
                mcpServers: { [weak self] in await self?.mcpServers.wireServers() ?? [] }
            )
            var configuration = chatOpener.configuration(for: purpose, launcher: launcher)
            // Installed whatever the boundary is now: it is read at every resolve, a retry's and a
            // terminal sign-in's included, so a chat whose worktree is bounded while it is open
            // cannot come back unbounded. With full access the launch passes through untouched.
            let resolve = configuration.resolveLaunch
            let isRetry = Mutex(false)
            configuration.resolveLaunch = { [weak self] progress in
                guard let self else { throw CancellationError() }
                var (resolve, exported) = (resolve, exported)
                // What was missing may have been installed since, into a folder only a new shell knows.
                if isRetry.withLock({ let was = $0; $0 = true; return was }) {
                    await self.refreshLoginEnvironment(force: true)
                    if let launcher = await self.chatLauncher(for: adapter, forSession: true) {
                        resolve = await self.chatOpener.configuration(for: purpose, launcher: launcher).resolveLaunch
                        exported = await LoginEnvironment.exported.value ?? [:]
                    }
                }
                let launch = try await resolve(progress)
                return try await self.boundedChatLaunch(launch, for: .session(id), in: worktree, adapter: adapter, support: support, exported: exported)
            }
            let chat = ChatSession(configuration: configuration)
            chat.onEvent = { [weak self, weak chat] event in
                // A chat replaced by a restart or a switch may still be finishing a step.
                guard let self, let chat, self.chat(of: id) === chat else { return }
                self.receive(event, for: id)
            }
            // Stored before it starts, so the tab shows it installing or connecting.
            show(chat, for: id)
            // Review comments can go into the composer at once. Waiting for the agent would run
            // into the delivery timeout while a first install downloads.
            deliverPendingReview(to: id)
            await chat.start()
        }
    }

    /// Puts a new chat into the session's tab, with what was typed there before and never sent.
    func show(_ chat: ChatSession, for id: Session.ID) {
        ensureLive(id).process.chat = chat
        unsentPrompts.give(to: chat, of: id)
    }

    /// Only kept for the chats and runs it belongs to. None of it is sent.
    func restoreUnsentText() {
        unsentPrompts = UnsentPrompts(unsentPromptStore.loaded.prompts)
        orchestrator.keptGoals = unsentPromptStore.loaded.goals
    }

    /// Writes what was typed and never sent. The chats and runs keep it too.
    func saveUnsentText() {
        if canSave { unsentPromptStore.save(unsentText) }
    }

    /// The same for a quit. True only when it is on disk now.
    @discardableResult
    func saveUnsentTextNow() -> Bool {
        canSave && unsentPromptStore.saveNow(unsentText)
    }

    /// Call when text of `id`, a session or run, was sent. If the file still had it, a crash would bring
    /// it back as unsent.
    func unsentTextTaken(of id: UUID) {
        if unsentPromptStore.holds(id) { saveUnsentText() }
    }

    private var unsentText: UnsentPromptStore.Contents {
        var prompts = unsentPrompts
        // First messages whose chat hasn't started yet.
        for (id, live) in liveSessions where workspace.session(id: id)?.effectiveInterface == .acp {
            if let prompt = live.initialPrompt { prompts.add(prompt, to: id) }
        }
        var contents = UnsentPromptStore.Contents(
            prompts: prompts.all(with: sessions(with: \.chat).map { ($0.id, $0.part) }),
            goals: orchestrator.unsentGoals
        )
        // A closed tab can't come back after a quit, but a damaged workspace that was set aside can.
        if !store.hasRecentBackup() {
            let sessions = workspace.allSessionIDs.union(workspace.allArchivedWorktrees.flatMap(\.sessions).map(\.id))
            let runs = workspace.allOrchestratorRunIDs.union(workspace.archivedOrchestratorRunIDs)
            contents.prompts = contents.prompts.filter { sessions.contains($0.key) }
            contents.goals = contents.goals.filter { runs.contains($0.key) }
        }
        return contents
    }

    /// Deletes old images pasted into chats, except those an unsent prompt still uses.
    func removeOldPastedImages() {
        guard canSave, chatAgents != nil else { return }
        var needed = unsentPrompts.files
        var known: Set<Session.ID> = []
        for (id, chat) in sessions(with: \.chat) {
            guard let files = chat.filesOfUnsentPrompts else { continue }
            needed.formUnion(files)
            known.insert(id)
        }
        for chat in orchestrator.entries.values.flatMap(\.runtime.chats.values) { needed.formUnion(chat.filesOfUnsentPrompts ?? []) }
        let (images, journals) = (chatOpener.pastedImages, remoteChatsDirectory)
        Task.detached(priority: .background) {
            // A chat that isn't open yet can have queued prompts in its journal that use more of them.
            guard RemoteChatAgent.chatsWithJournals(in: journals).isSubset(of: known) else { return }
            images.removeOld(keeping: needed)
        }
    }

    /// `launch` wrapped for `owner`'s boundary, unchanged when it has full access by now. Throws,
    /// failing the chat's launch, rather than return it unbounded otherwise. For a session's chat
    /// and a run's alike.
    func boundedChatLaunch(
        _ launch: ChatLaunch,
        for owner: BoundaryOwner,
        in worktree: Worktree,
        adapter: any AgentAdapter,
        support: ACPSupport,
        exported: [String: String]
    ) async throws -> ChatLaunch {
        let environment = LoginEnvironment.resolvedEnvironment(exported: exported).merging(launch.environment) { $1 }
        guard let profile = try await boundaryProfile(for: owner, in: worktree, adapter: adapter, environment: environment) else { return launch }
        var bounded = launch.bounded(by: support)
        bounded.environment.merge(boundedSessionEnvironment) { $1 }
        return try bounded.wrapped(profile: profile)
    }

    /// The launcher Settings uses to show and update an agent's chat adapter, outside any session.
    /// Nil for an agent without chat, and in previews, which have no registry.
    ///
    /// `forSession` is for an agent that works for the user, such as one of a run, which gets what
    /// terminal sessions get to reach the app (`commandLineSessionEnvironment`). One that lists
    /// conversations or writes a suggestion works for the app and has no use for it.
    ///
    /// Only `launchChat` and the agents of an orchestrated run are bounded to a worktree, through
    /// `boundedChatLaunch`. The agents that work for the app run in the app's own scratch folders,
    /// not in any worktree, so there is no boundary to read for them and they start unbounded.
    func chatLauncher(for adapter: any AgentAdapter, forSession: Bool = false) async -> ChatLauncher? {
        chatLauncher(for: adapter, inPATH: await loginPATH.value, exported: await LoginEnvironment.exported.value ?? [:], forSession: forSession)
    }

    /// The state of the agent's adapter on this Mac, or on `machine`. Kept here and not in the row
    /// that shows it, so what was started there goes on without it.
    func chatAdapterStatus(for agentID: String, on machine: UUID? = nil) -> ChatAdapterStatus {
        let place = ChatAdapterPlace(agentID: agentID, machine: machine)
        if let status = chatAdapterStatuses[place] { return status }
        let status = ChatAdapterStatus()
        chatAdapterStatuses[place] = status
        return status
    }

    /// Synchronous once the PATH and the shell's exports are known, so `launchChat` can build it
    /// without a suspension between its staleness checks and storing the chat.
    private func chatLauncher(for adapter: any AgentAdapter, inPATH path: String, exported: [String: String], forSession: Bool) -> ChatLauncher? {
        guard let sources = chatAgents, let support = adapter.acp else { return nil }
        let commandLine: (variables: [String: String], pathPrefix: String?) = forSession ? commandLineSessionEnvironment : ([:], nil)
        let chosen = settings.executablePath(for: adapter.id).map { Self.locateExecutable(adapter, override: $0, inPATH: path) }
        let cliPath = chosen?.path ?? LoginEnvironment.locate(adapter.executableName, inPATH: path)
        return ChatLauncher(
            agentName: adapter.displayName,
            support: support,
            cliPath: cliPath.map { URL(fileURLWithPath: $0) },
            loginPATH: path,
            shellEnvironment: LoginShellEnvironment.sessionVariables(from: exported),
            sessionEnvironment: commandLine.variables,
            sessionPATHPrefix: commandLine.pathPrefix,
            locate: { name in LoginEnvironment.locate(name, inPATH: path).map { URL(fileURLWithPath: $0) } },
            registry: sources.registry,
            installer: sources.installer
        )
    }

    /// Opens the app's chats and the agents' side work. Scratch folders go next to the runs, in
    /// the app's own support data.
    var chatOpener: ChatOpener {
        ChatOpener(
            clientInfo: Self.chatClientInfo,
            scratchRoot: runsDirectory.deletingLastPathComponent(),
            // Files for @ mentions. Checked at each listing and not here, since git can be
            // installed while the chat is open. Throwing makes the chat walk the folder itself.
            listFiles: { [weak self, git] folder in
                guard await self?.isGitAvailable == true else { throw CocoaError(.featureUnsupported) }
                return try await git.listFiles(in: folder)
            }
        )
    }

    func receive(_ event: ChatSession.Event, for id: Session.ID) {
        guard let session = workspace.session(id: id) else { return }
        // What an agent offers and has used up there says nothing about the one here.
        let isRemote = remote(of: id) != nil
        switch event {
        case .agent(let event):
            if !isRemote, event == .sessionStarted, let chat = chat(of: id) {
                modelCatalogs.remember(chat.controls, for: session.agent.rawValue)
                chatFacts.remember(chat.agentCapabilities, for: session.agent.rawValue)
            }
            if event == .sessionStarted, activities[id]?.needsUser == true {
                // Starting after a sign-in is what answers it, and `apply` would leave a request
                // in place when the session starts.
                resolveAttention(of: id, to: .finished)
            }
            apply(event, to: id)
            // The chat's agent writes the same logs as the CLI.
            switch event {
            case .turnFinished, .turnFailed, .turnInterrupted: if !isRemote { refreshUsage(of: session.agent.adapter) }
            default: break
            }
            // An answer proves the agent is signed in.
            if !isRemote, case .turnFinished = event { agentSuggestions.needSignIn.remove(session.agent.rawValue) }
            if event == .sessionStarted, let chat = chat(of: id), let prompt = live(id)?.initialPrompt {
                live(id)?.initialPrompt = nil
                // Taken first, so no later start can send it again. A chat that cannot take it now,
                // such as one a review comment just began a turn in, gets it as its draft instead.
                if !chat.send(text: prompt) { chat.addToDraft(prompt) }
            }
            if event == .promptSubmitted, let chat = chat(of: id) { suggestTitle(for: id, from: chat) }

        case .agentSessionIDConfirmed(let agentSessionID):
            guard session.agentSessionID != agentSessionID else { return }
            mutate { $0.updateSession(id: id) { $0.agentSessionID = agentSessionID } }
            invalidateHistory(ofSession: id)

        case .titleChanged(let title):
            // Kept apart from the user's own title, which `displayTitle` puts first.
            let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, session.agentTitle != title else { return }
            mutate { $0.updateSession(id: id) { $0.agentTitle = title } }
            invalidateHistory(ofSession: id)

        case .usageChanged(let used, let size):
            guard size > 0 else { return }
            let percent = Double(used) / Double(size) * 100
            // No transcript path: the prompt cache countdown reads Claude's terminal transcript,
            // and a chat has no status line that would name it.
            recordContext(
                SessionContext(usedTokens: max(used, 0), windowSize: size, usedPercent: min(max(percent, 0), 100), transcriptPath: nil, model: nil),
                for: id
            )

        case .unsentTextTaken:
            unsentTextTaken(of: id)

        case .agentNotice:
            // The chat shows it; the sidebar and notifications are for the agent needing the user.
            break

        case .failed(let failure):
            if let event = failure.statusEvent {
                apply(event, to: id)
            } else {
                // The user canceled the start. Leaving it at starting would spin in the sidebar for good.
                resolveAttention(of: id, to: .notStarted)
            }
        }
    }

    // MARK: Stopping

    /// How long a restart, a switch or a closed tab gives the old chat's agent to exit before it
    /// is stopped.
    static let chatStopLimit: Duration = .seconds(2)

    /// Shuts a chat down that is being replaced. A restart or a switch opens the same conversation
    /// again, through `session/load` or `claude --resume`, and two agents must not work on one
    /// conversation at once, so the new launch waits for this; see `waitForStoppingChat(of:)`.
    /// The chat cancels its turn first and its agent gets `chatStopLimit` to exit, so the wait
    /// stays short.
    func stopReplacedChat(_ chat: ChatSession, of id: Session.ID) {
        track(Task { await chat.shutDown(exitWithin: Self.chatStopLimit) }, of: id)
    }

    /// Shuts down the chat of a tab that was closed, which also asks the agent to close the
    /// conversation (`session/close`) so it frees what it holds for it. Closing deletes nothing,
    /// so undoing the close loads the conversation again; that reopening waits for this like a
    /// restart does, rather than load the conversation while the old agent still closes it.
    /// Released without this, the agent's process would outlive the tab.
    func stopClosedChat(_ chat: ChatSession, of id: Session.ID) {
        track(Task { await chat.shutDown(exitWithin: Self.chatStopLimit, closingSession: true) }, of: id)
    }

    /// Kept until the agent is gone, even if the tab closes first: undoing the close and archiving the
    /// worktree both have to wait for it.
    private func track(_ stopping: Task<Void, Never>, of id: Session.ID) {
        stoppingChats[id] = stopping
        // Nothing may come to wait for it, when the close is never undone.
        Task { [weak self] in
            await stopping.value
            if self?.stoppingChats[id] == stopping { self?.stoppingChats[id] = nil }
        }
    }

    /// Returns once the chat a restart, a switch or a close replaced has stopped. Callers check again that
    /// their launch is still wanted afterwards: the session may have been closed or switched again.
    func waitForStoppingChat(of id: Session.ID) async {
        guard let stopping = stoppingChats[id] else { return }
        await stopping.value
        if stoppingChats[id] == stopping { stoppingChats[id] = nil }
    }

    // MARK: Terminal or chat

    /// Whether a new session of `agent` can be a chat. A Claude that works on a machine from this Mac
    /// can't: only a terminal shows that one.
    func canChat(with agent: any AgentAdapter, on machine: UUID?) -> Bool {
        agent.acp != nil && !keepsClaudeHere(agent, on: machine)
    }

    /// What a plain New Session of `agent` opens as. The "in Chat" and "in Terminal" items offer
    /// the other one, see `alternateInterface(for:on:)`.
    func defaultInterface(for agent: any AgentAdapter, on machine: UUID?) -> SessionInterface {
        .forNewSession(of: agent, preferred: settings.interface(for: agent.id), usesPreset: false, onlyInTerminal: !canChat(with: agent, on: machine))
    }

    /// Nil for an agent that only runs one way there.
    func alternateInterface(for agent: any AgentAdapter, on machine: UUID?) -> SessionInterface? {
        canChat(with: agent, on: machine) ? defaultInterface(for: agent, on: machine).other : nil
    }

    /// Whether the session is a chat of a Claude that can only be shown in a terminal, because it runs on
    /// this Mac for a machine.
    func needsTerminal(_ id: Session.ID) -> Bool {
        guard let session = workspace.session(id: id), session.effectiveInterface == .acp,
              let machine = workspace.worktree(containing: id)?.path.machineID.flatMap(remoteMachines.machine)
        else { return false }
        return keepsClaudeHere(session, on: machine)
    }

    /// Whether the session may move between terminal and chat. Presets and scripts are terminal
    /// only, and an agent that keeps separate conversations in each could not carry this one over.
    /// The other side also needs its engine: without Ghostty there is no terminal to switch to.
    func canSwitchInterface(_ id: Session.ID) -> Bool {
        guard let session = workspace.session(id: id), let support = session.agent.adapter.acp,
              session.script == nil, script(of: id) == nil, session.arguments == nil,
              session.effectiveInterface == .acp ? hasTerminalEngine : chatAgents != nil
        else { return false }
        if session.effectiveInterface == .terminal, let machine = workspace.worktree(containing: id)?.path.machineID.flatMap(remoteMachines.machine),
           keepsClaudeHere(session, on: machine) { return false }
        return ChatOpener.canCarryConversation(of: support, hasConversation: session.agentSessionID != nil)
    }

    /// Restarts the session as `interface`. The agent's session id stays, so the terminal resumes
    /// the conversation through the adapter's resume command and the chat loads it. An agent whose
    /// id the app presets (Claude, OpenCode) has none saved until a first turn has proved the
    /// conversation exists, and then the other side starts a new one.
    func setInterface(_ interface: SessionInterface, for id: Session.ID) {
        guard canSwitchInterface(id), workspace.session(id: id)?.effectiveInterface != interface else { return }
        forgetRemoteProgram(of: id)
        tearDown(id, restarting: true)
        mutate { $0.updateSession(id: id) { $0.interface = interface } }
        ensureRunning(id)
    }

    // MARK: Links

    /// Opens what an agent on another machine linked to, at the line it named, as a link to a file of
    /// this Mac does.
    func openRemoteFile(_ url: URL, at position: MarkdownFilePosition?, in worktreeID: Worktree.ID) {
        // Asked before opening, see `openSessionLink`.
        if let position { EditorReveal.request(url, line: position.line, column: position.column) }
        openFile(url, in: worktreeID, preview: true)
    }

    /// A path ⌘-clicked in a terminal on another machine. Unlike a link in a reply it may be any text that
    /// looks like one, so nothing opens unless it is there.
    func openRemoteTerminalPath(_ path: String, from sessionID: Session.ID) {
        guard let worktree = workspace.worktree(containing: sessionID) else { return }
        let places = ChatLinkPolicy.remoteFiles(named: path, in: ChatFolder(worktree.path.path(percentEncoded: false)))
        guard !places.isEmpty else { return }
        Task {
            guard let files = try? await RemoteFolderListing.existingFiles(places.map(\.url)),
                  let found = places.first(where: { files.contains($0.url) }), workspace.worktree(id: worktree.id) != nil
            else { return }
            openRemoteFile(found.url, at: found.position, in: worktree.id)
        }
    }

    /// A link in a chat reply. Agent output is untrusted, and stricter rules than the terminal's
    /// apply, because Markdown hides where a link really goes: folders, apps and anything that
    /// runs are only shown in Finder, never opened. Option flips where a file or web page opens,
    /// like ⌘⌥-click in a terminal.
    func openChatLink(_ url: URL, from sessionID: Session.ID) {
        if let worktree = workspace.worktree(containing: sessionID), worktree.path.isRemote,
           let file = ChatLinkPolicy.remoteFile(for: url, in: ChatFolder(worktree.path.path(percentEncoded: false))) {
            return openRemoteFile(file.url, at: file.position, in: worktree.id)
        }
        // Ahead of the policy, which looks the file up to decide.
        if url.isFileURL, !canReachFiles(ofWorktree: workspace.worktree(containing: sessionID)?.id) { return }
        let alternate = NSEvent.modifierFlags.contains(.option)
        switch ChatLinkPolicy.destination(for: url) {
        case .web(let url): openSessionLink(.web(url), alternate: alternate, from: sessionID)
        case .mail(let url): openSessionLink(.mail(url), alternate: alternate, from: sessionID)
        case .file(let url, let position):
            let position = position.map { TerminalLink.Position(line: $0.line, column: $0.column) }
            openSessionLink(.file(url, position: position), alternate: alternate, from: sessionID)
        case .reveal(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
        case nil: break
        }
    }
}

extension ChatSession {
    /// What the sidebar peek and the tab switcher show of a chat in place of a terminal's last lines:
    /// the agent's last reply, or what the chat is busy with or stuck on. Nil for a chat with
    /// nothing said yet.
    var previewText: String? {
        switch phase {
        case .starting(let step):
            switch step {
            case .preparing, .connecting: String(localized: "Starting \(agentName)…")
            case .installing(let name, _): String(localized: "Installing \(name)…")
            case .restoringHistory: String(localized: "Restoring the conversation…")
            case .signingIn: String(localized: "Signing in to \(agentName)…")
            }
        case .failed(let failure):
            failure.title
        case .ready:
            lastAgentText
        case .ended(let ending):
            lastAgentText ?? ending.message
        }
    }
}

extension SessionInterface {
    /// The word the user sees. "ACP" stays out of the interface.
    var title: String {
        switch self {
        case .terminal: String(localized: "Terminal")
        case .acp: String(localized: "Chat")
        }
    }

    var symbolName: String {
        switch self {
        case .terminal: "terminal"
        case .acp: "bubble.left.and.text.bubble.right"
        }
    }

    var other: SessionInterface {
        switch self {
        case .terminal: .acp
        case .acp: .terminal
        }
    }
}
