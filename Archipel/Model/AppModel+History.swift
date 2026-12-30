import ACPKit
import AgentKit
import ArchipelCore
import ChatUI
import Foundation
import RemoteClaudeKit
import RemoteFolderKit

/// The agents' earlier conversations, one list per agent and worktree, shared by the chat tabs of
/// that agent in that worktree. Held in memory only, and fetched only when the user looks.
@MainActor
final class ChatHistories {
    struct Key: Hashable {
        var agentID: String
        /// The worktree's path, standardized, so two spellings of one folder share a list.
        var path: String
        /// The conversations of a Claude that runs on this Mac for a project on a machine, which knows
        /// nothing of them.
        var isKeptHere = false
    }

    final class Entry {
        let model: ChatHistory
        /// The one request in flight for this list.
        var task: Task<Void, Never>?
        /// Where the next page comes from.
        var cursor: Cursor?

        /// A cursor only works for the agent process that returned it, so it is stored with that chat.
        /// The chat is weak because these lists live until the app quits, and would otherwise keep the
        /// whole transcript of a closed chat in memory.
        struct Cursor {
            weak var chat: ChatSession?
            let value: String
        }

        init(model: ChatHistory) {
            self.model = model
        }
    }

    private var entries: [Key: Entry] = [:]
    /// Nil in previews, which keep nothing.
    private let defaults: UserDefaults?

    init(defaults: UserDefaults?) {
        self.defaults = defaults
    }

    // MARK: Deletions the agent has not confirmed

    private static let deletionsKey = "history.unfinishedDeletions"

    private static func name(of key: Key) -> String {
        [key.agentID, key.isKeptHere ? "here" : "", key.path].joined(separator: ":")
    }

    func unfinishedDeletions(in key: Key) -> Set<String> {
        let all = defaults?.dictionary(forKey: Self.deletionsKey) as? [String: [String]]
        return Set(all?[Self.name(of: key)] ?? [])
    }

    func keep(unfinishedDeletions ids: Set<String>, in key: Key) {
        guard let defaults else { return }
        var all = defaults.dictionary(forKey: Self.deletionsKey) as? [String: [String]] ?? [:]
        all[Self.name(of: key)] = ids.isEmpty ? nil : ids.sorted()
        defaults.set(all.isEmpty ? nil : all, forKey: Self.deletionsKey)
    }

    func entry(for key: Key, make: () -> ChatHistory) -> Entry {
        if let entry = entries[key] { return entry }
        let entry = Entry(model: make())
        entries[key] = entry
        return entry
    }

    func existing(_ key: Key) -> Entry? {
        entries[key]
    }

    func entries(ofAgent agentID: String) -> [Entry] {
        entries.filter { $0.key.agentID == agentID }.map(\.value)
    }
}

extension AppModel {
    /// Pages fetched in one go when no chat of the agent is ready and the agent is started only
    /// to list. Its cursors end with its process, so these are all the list can show.
    static let historyServicePageLimit = 5

    /// One agent's list in History, with what is needed to fetch and open from it.
    struct HistorySource {
        let agent: any AgentAdapter
        let key: ChatHistories.Key
        let model: ChatHistory
    }

    // MARK: Lists

    /// The agents History lists: enabled ones that speak ACP, since the list comes from their
    /// chat adapter, and whose CLI is installed. Not `canStartSession`, which lets the default
    /// agent through so its key is never dead; a list would only fail for it.
    func historyAgents(on machine: UUID?) -> [any AgentAdapter] {
        agentsInMenuOrder.filter { $0.acp != nil && isInstalled($0, on: machine) }
    }

    func isHistoryAgent(_ agent: any AgentAdapter, on machine: UUID?) -> Bool {
        historyAgents(on: machine).contains { $0.id == agent.id }
    }

    /// Whether History has anything to look at in the window: an open worktree and an agent to ask.
    func canShowHistory(in window: WindowModel) -> Bool {
        window.openWorktree.map { !historyAgents(on: $0.path.machineID).isEmpty } ?? false
    }

    /// Whether the session's own history panel can open: a chat on screen whose agent lists its
    /// conversations.
    func canShowChatHistory(for sessionID: Session.ID) -> Bool {
        guard workspace.session(id: sessionID)?.effectiveInterface == .acp,
              let chat = chat(of: sessionID), chat.canShowHistory, chat.canListSessions,
              let history = chatHistory(forSession: sessionID)
        else { return false }
        return history.isSupported
    }

    /// The list the chat tab of `sessionID` shows, made on first use. Nil for a session of an
    /// agent without chat support.
    func chatHistory(forSession sessionID: Session.ID) -> ChatHistory? {
        guard let key = historyKey(for: sessionID) else { return nil }
        return historyEntry(for: key).model
    }

    /// Any interface: a terminal session's conversations are listed by the agent's chat adapter
    /// as well, for agents that share conversation ids between the two.
    private func historyKey(for sessionID: Session.ID) -> ChatHistories.Key? {
        guard let session = workspace.session(id: sessionID), session.agent.adapter.acp != nil,
              let worktree = workspace.worktree(containing: sessionID)
        else { return nil }
        let isKeptHere = worktree.path.machineID.flatMap(remoteMachines.machine).map { keepsClaudeHere(session, on: $0) } ?? false
        return historyKey(agent: session.agent.adapter, worktree: worktree, isKeptHere: isKeptHere)
    }

    private func historyKey(agent: any AgentAdapter, worktree: Worktree, isKeptHere: Bool) -> ChatHistories.Key {
        ChatHistories.Key(agentID: agent.id, path: Self.historyPath(worktree.path), isKeptHere: isKeptHere)
    }

    private static func historyPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private func historyEntry(for key: ChatHistories.Key) -> ChatHistories.Entry {
        chatHistories.entry(for: key) {
            let model = ChatHistory(unfinishedDeletions: chatHistories.unfinishedDeletions(in: key))
            model.performDelete = { [weak self] id in
                await self?.deleteConversation(id, key: key)
            }
            model.keepDeletions = { [weak self] ids in
                // Quitting ends the agents, and one that is cut off has not refused anything.
                guard let self, !self.isShuttingDown else { return }
                self.chatHistories.keep(unfinishedDeletions: ids, in: key)
            }
            return model
        }
    }

    /// Every list History shows for the worktree, made on first use, each told which of its
    /// conversations a tab holds. Nothing is fetched here.
    func historySources(in worktreeID: Worktree.ID) -> [HistorySource] {
        guard let worktree = workspace.worktree(id: worktreeID) else { return [] }
        return historyAgents(on: worktree.path.machineID).map { agent in
            let key = historyKey(agent: agent, worktree: worktree, isKeptHere: keepsClaudeHere(agent, on: worktree.path.machineID))
            let model = historyEntry(for: key).model
            markConversationsInUse(in: model, agentID: key.agentID)
            return HistorySource(agent: agent, key: key, model: model)
        }
    }

    /// The bundle a chat view gets to show and act on its list.
    func historyActions(for history: ChatHistory, sessionID: Session.ID) -> ChatViewActions.History {
        ChatViewActions.History(
            model: history,
            refresh: { [weak self] trigger in self?.refreshHistory(for: sessionID, trigger: trigger) },
            loadMore: { [weak self] in self?.loadMoreHistory(for: sessionID) },
            open: { [weak self] entry in self?.openConversation(entry, from: sessionID) }
        )
    }

    /// The conversation ids held by sessions of the agent, in the workspace or in a chat that has
    /// not confirmed its id yet.
    private func openConversations(ofAgent agentID: String) -> Set<String> {
        var open = Set(workspace.allSessions.lazy.filter { $0.agent.rawValue == agentID }.compactMap(\.agentSessionID))
        for (id, chat) in sessions(with: \.chat) where workspace.session(id: id)?.agent.rawValue == agentID {
            if let conversation = chat.agentSessionID { open.insert(conversation) }
        }
        return open
    }

    /// Cheap, and tabs and runs come and go between looks.
    private func markConversationsInUse(in history: ChatHistory, agentID: String) {
        history.openConversations = openConversations(ofAgent: agentID)
        history.runConversations = Set(orchestrator.entries.values.flatMap { runConversations(of: $0, agentID: agentID) })
    }

    /// The conversations a run goes on with or may go back to. They are listed like any other, since
    /// its agents work in the worktree.
    private func runConversations(of entry: OrchestratorStore.Entry, agentID: String) -> Set<String> {
        let agent = AgentKind(rawValue: agentID)
        let run = entry.engine.run
        // One that has only just started is not in the run's own record yet.
        let live = run.agentSessions.lazy.filter { $0.agent == agent && $0.endedAt == nil }.compactMap { entry.runtime.chats[$0.id]?.agentSessionID }
        return run.conversationsInUse(by: agent).union(live)
    }

    /// A ready chat of the agent that can list conversations, the asking tab's own first. Its
    /// connection is open already, so asking it costs nothing.
    private func liveHistoryChat(for key: ChatHistories.Key, on machine: UUID?, preferring sessionID: Session.ID?) -> ChatSession? {
        if let sessionID, let own = chat(of: sessionID), own.phase.isReady, own.canListSessions { return own }
        return sessions(with: \.chat).first { id, chat in
            chat.phase.isReady && chat.canListSessions && workspace.session(id: id)?.agent.rawValue == key.agentID && remote(of: id)?.machine == machine
        }?.part
    }

    // MARK: Fetching

    /// The chat tab's list, for its welcome.
    func refreshHistory(for sessionID: Session.ID, trigger: ChatHistory.Trigger) {
        guard let key = historyKey(for: sessionID), let worktree = workspace.worktree(containing: sessionID) else { return }
        refreshHistory(for: key, in: worktree, preferring: sessionID, trigger: trigger)
    }

    /// Every list of the worktree at once. Each fetch runs on its own, so a slow agent does not
    /// hold up the others.
    func refreshHistory(in worktreeID: Worktree.ID, trigger: ChatHistory.Trigger) {
        guard let worktree = workspace.worktree(id: worktreeID) else { return }
        for source in historySources(in: worktreeID) {
            refreshHistory(for: source.key, in: worktree, trigger: trigger)
        }
    }

    /// Fetches the list unless the one held is fresh or a fetch is already under way. A welcome
    /// only ever asks a chat that is connected, so a new tab never starts a second agent process
    /// for its list; History may start one, without installing anything, when no chat of the
    /// agent is ready to ask.
    func refreshHistory(for key: ChatHistories.Key, in worktree: Worktree, preferring sessionID: Session.ID? = nil, trigger: ChatHistory.Trigger) {
        let entry = historyEntry(for: key)
        let history = entry.model
        markConversationsInUse(in: history, agentID: key.agentID)
        // The agent on this Mac knows nothing of conversations held on another machine.
        let machine = key.isKeptHere ? nil : worktree.path.machineID
        let keptFolder = key.isKeptHere ? RemotePath(worktree.path).map { RemoteClaudeLaunch.workingFolder(for: $0, in: Self.remoteClaudeFolder) } : nil
        let cwd = keptFolder?.path(percentEncoded: false) ?? ChatHistory.agentFolder(worktree.path.path(percentEncoded: false))
        let adapter = AgentKind(rawValue: key.agentID).adapter
        let agentName = adapter.displayName
        let live = key.isKeptHere ? nil : liveHistoryChat(for: key, on: machine, preferring: sessionID)
        // A list that stops short can go on now that there is a chat to ask.
        let isOutdated = history.needsRefresh(for: trigger, at: .now) || (history.isCut && live != nil)
        guard entry.task == nil, history.isSupported, isOutdated else { return }
        if live == nil, trigger == .welcome { return }
        history.beginLoading()
        entry.task = Task { [weak self] in
            defer { entry.task = nil }
            do {
                if let live {
                    let page = try await live.listSessions(cwd: cwd, cursor: nil)
                    history.canDelete = live.canDeleteSessions
                    entry.cursor = page.nextCursor.map { .init(chat: live, value: $0) }
                    history.receive(ChatHistory.records(from: page.sessions, in: cwd), hasMore: entry.cursor != nil, replacing: true, at: .now)
                } else if machine == nil, let found = await self?.localConversations(of: adapter, in: cwd) {
                    entry.cursor = nil
                    // Listing took no adapter, but deleting is still the agent's to do.
                    let canDelete = await self?.hasHistoryAdapter(adapter) ?? false
                    history.canDelete = canDelete && !key.isKeptHere
                    let records = found.map { ChatHistory.Record(id: $0.id, title: $0.title, updatedAt: $0.updatedAt) }
                    history.receive(records, hasMore: false, replacing: true, at: .now)
                } else {
                    guard let self, !key.isKeptHere, let service = try await self.historyService(for: adapter, on: machine) else {
                        history.fail(.unsupported)
                        return
                    }
                    let (sessions, isCut) = try await service.listing(in: cwd, pageLimit: Self.historyServicePageLimit)
                    // The service's process is gone by now, and its cursors with it, so what it
                    // fetched is all there is to page through.
                    entry.cursor = nil
                    history.receive(ChatHistory.records(from: sessions, in: cwd), hasMore: false, isCut: isCut, replacing: true, at: .now)
                }
            } catch {
                history.fail(ChatHistory.failure(for: error, agentName: agentName))
            }
        }
    }

    func loadMoreHistory(for sessionID: Session.ID) {
        guard let key = historyKey(for: sessionID), let worktree = workspace.worktree(containing: sessionID) else { return }
        loadMoreHistory(for: key, in: worktree)
    }

    /// The next page, through the chat that handed out the cursor. A chat that has since been
    /// replaced or restarted cannot continue it, so the list starts over.
    func loadMoreHistory(for key: ChatHistories.Key, in worktree: Worktree) {
        guard let entry = chatHistories.existing(key), entry.task == nil else { return }
        let agentName = AgentKind(rawValue: key.agentID).adapter.displayName
        let history = entry.model
        guard history.hasMore, let cursor = entry.cursor else { return }
        guard let chat = cursor.chat, sessions(with: \.chat).contains(where: { $0.part === chat }), chat.phase.isReady, chat.canListSessions else {
            entry.cursor = nil
            refreshHistory(for: key, in: worktree, trigger: .retry)
            return
        }
        let cwd = ChatHistory.agentFolder(worktree.path.path(percentEncoded: false))
        history.beginLoading()
        entry.task = Task {
            defer { entry.task = nil }
            do {
                let page = try await chat.listSessions(cwd: cwd, cursor: cursor.value)
                // An agent that hands back the cursor it was given would page forever.
                entry.cursor = page.nextCursor.flatMap { $0 == cursor.value ? nil : .init(chat: chat, value: $0) }
                history.receive(ChatHistory.records(from: page.sessions, in: cwd), hasMore: entry.cursor != nil, replacing: false, at: .now)
            } catch {
                history.fail(ChatHistory.failure(for: error, agentName: agentName))
            }
        }
    }

    /// The agent's conversations in the folder as its CLI's own files list them, which starts
    /// nothing and needs nothing installed. Nil for an agent without such files to read, or when
    /// they cannot say.
    private func localConversations(of adapter: any AgentAdapter, in folder: String) async -> [LocalConversation]? {
        guard let reader = adapter.localConversations else { return nil }
        let (environment, home) = await conversationsHome()
        return await Task.detached { reader.list(folder, environment, home) }.value
    }

    /// The file the agent keeps the conversation `id` in, or nil when it can't be found.
    func conversationFile(_ id: String, of adapter: any AgentAdapter, in folder: String) async -> URL? {
        guard let reader = adapter.localConversations else { return nil }
        let (environment, home) = await conversationsHome()
        return await Task.detached { reader.file(id, folder, environment, home) }.value
    }

    private func conversationsHome() async -> (environment: [String: String], home: URL) {
        let environment = await LoginEnvironment.resolvedEnvironment()
        // The CLI finds its files through HOME, which a login shell or a test can point elsewhere.
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        return (environment, home)
    }

    /// Whether the agent can be started to list or delete without installing anything first.
    private func hasHistoryAdapter(_ adapter: any AgentAdapter) async -> Bool {
        guard let launcher = await chatLauncher(for: adapter) else { return false }
        return await ChatOpener.missingPart(of: launcher) == nil
    }

    /// A connection to the agent for when no chat of it is ready. Starts the adapter that is
    /// installed already in a folder of its own: the worktree goes in the request as `cwd`, so
    /// nothing needs to start where the user's project and its agent instructions are.
    private func historyService(for adapter: any AgentAdapter, on machine: UUID?) async throws -> ChatAgentService? {
        if let machine { return try await remoteHistoryService(for: adapter, on: machine) }
        guard let launcher = await chatLauncher(for: adapter) else { return nil }
        return try? chatOpener.service(for: .history, launcher: launcher)
    }

    /// Installs the agent's chat adapter, which History offers when the agent's list could not be
    /// asked for without it, and then asks again. Only ever on the user's word: nothing else
    /// downloads it outside a chat.
    func installHistoryAdapter(for key: ChatHistories.Key, in worktreeID: Worktree.ID) async {
        let adapter = AgentKind(rawValue: key.agentID).adapter
        do {
            if let machine = workspace.worktree(id: worktreeID)?.path.machineID {
                guard let machine = remoteMachines.machine(machine), let launcher = remoteChatLauncher(for: adapter, on: machine) else { return }
                try await launcher.update()
            } else {
                guard let launcher = await chatLauncher(for: adapter) else { return }
                try await launcher.update()
            }
        } catch {
            historyEntry(for: key).model.fail(.message(error.localizedDescription))
            return
        }
        guard let worktree = workspace.worktree(id: worktreeID) else { return }
        refreshHistory(for: key, in: worktree, trigger: .retry)
    }

    /// Asks the agent to delete a conversation; returns what to tell the user when it could not.
    private func deleteConversation(_ id: String, key: ChatHistories.Key) async -> String? {
        let adapter = AgentKind(rawValue: key.agentID).adapter
        // A tab may have opened it during the undo window.
        guard !openConversations(ofAgent: key.agentID).contains(id) else { return String(localized: "This conversation is open in a tab.") }
        guard !orchestrator.entries.values.contains(where: { runConversations(of: $0, agentID: key.agentID).contains(id) }) else {
            return String(localized: "This conversation is used by a run.")
        }
        let machine = ChatFolder(key.path).machine
        let live = sessions(with: \.chat).first { sessionID, chat in
            remote(of: sessionID)?.machine == machine && chat.phase.isReady && chat.canDeleteSessions && chat.agentSessionID != id
                && workspace.session(id: sessionID)?.agent.rawValue == key.agentID
        }?.part
        do {
            if let live {
                try await live.deleteSession(id: id)
            } else {
                guard let service = try await historyService(for: adapter, on: machine) else { return String(localized: "\(adapter.displayName) can't delete conversations.") }
                try await service.delete(id)
            }
            return nil
        } catch {
            switch ChatHistory.failure(for: error, agentName: adapter.displayName) {
            case .unsupported:
                chatHistories.existing(key)?.model.canDelete = false
                return String(localized: "\(adapter.displayName) can't delete conversations.")
            case .cancelled, .nothingToList, .adapterMissing:
                return String(localized: "The conversation couldn't be deleted.")
            case let .message(text):
                return text
            }
        }
    }

    // MARK: Invalidating

    /// Something the list shows changed for the session's agent and worktree: a conversation was
    /// started there or renamed. The next look fetches it again.
    func invalidateHistory(ofSession sessionID: Session.ID) {
        guard let key = historyKey(for: sessionID) else { return }
        chatHistories.existing(key)?.model.invalidate()
    }

    // MARK: Opening

    /// Where a conversation from History can open: chat when there is a chat engine, terminal
    /// when there is a terminal and the agent's CLI can resume this very id. The id becomes a word
    /// on the command line, so one the adapter does not accept never opens there.
    ///
    /// `keptHere` is for a conversation of a Claude that runs on this Mac for a machine.
    func historyInterfaces(for conversationID: String, agent: any AgentAdapter, keptHere: Bool = false) -> Set<SessionInterface> {
        guard let support = agent.acp else { return [] }
        var interfaces: Set<SessionInterface> = []
        if chatAgents != nil, !keptHere { interfaces.insert(.acp) }
        // The context only has to exist for the adapter to say whether it would resume; nothing
        // is launched from it.
        let probe = LaunchContext(
            archipelSessionID: UUID(), agentSessionID: conversationID,
            hookExecutableURL: URL(filePath: "/"), socketURL: URL(filePath: "/")
        )
        if hasTerminalEngine, support.sharesConversationIDs, agent.acceptsSessionID(conversationID),
           agent.resumeCommand(for: probe, agentSessionID: conversationID) != nil {
            interfaces.insert(.terminal)
        }
        return interfaces
    }

    /// Shows a conversation from the history: the tab or run that has it already, else this chat when it
    /// has nothing to lose, else a new chat tab beside this one. A conversation the agent no longer
    /// has opens as a new one, saying the earlier messages are not available.
    func openConversation(_ entry: ChatHistory.Entry, from sessionID: Session.ID) {
        guard let session = workspace.session(id: sessionID), let worktree = workspace.worktree(containing: sessionID) else { return }
        // In the window that shows the chat it was picked in.
        openConversation(entry, agent: session.agent.adapter, in: worktree, keptHere: false, interface: .acp, beside: sessionID, window: workspace.window(holding: worktree.id)?.id)
    }

    /// Shows a conversation from History in the worktree: the tab or run that has it already, else the
    /// focused tab when it is a blank chat of the agent and the conversation opens as a chat, else
    /// a new tab after the focused one. `interface` nil is the agent's usual one. `window` is where
    /// it is shown, nil for the active window.
    func openConversation(_ entry: ChatHistory.Entry, agent: any AgentAdapter, in worktreeID: Worktree.ID, interface: SessionInterface? = nil, window: WindowPlace.ID? = nil) {
        guard let worktree = workspace.worktree(id: worktreeID) else { return }
        var focused: Session.ID?
        if case .session(let id)? = worktree.focusedPane?.selectedTab?.content { focused = id }
        let machine = worktree.path.machineID
        openConversation(
            entry, agent: agent, in: worktree, keptHere: keepsClaudeHere(agent, on: machine),
            interface: interface ?? defaultInterface(for: agent, on: machine), beside: focused, window: window
        )
    }

    private func openConversation(_ entry: ChatHistory.Entry, agent: any AgentAdapter, in worktree: Worktree, keptHere: Bool, interface: SessionInterface, beside sessionID: Session.ID?, window: WindowPlace.ID?) {
        let kind = AgentKind(rawValue: agent.id)
        if let holder = workspace.session(agent: kind, agentSessionID: entry.id, preferring: worktree.id) {
            changingSelection(in: window, keyboard: .wentToTab) { $0.selectSession(holder.id) }
            return
        }
        // A chat that has not confirmed its conversation yet is in no session record.
        if let holder = sessions(with: \.chat).first(where: { id, chat in
            chat.agentSessionID == entry.id && workspace.session(id: id)?.agent == kind
        })?.id {
            changingSelection(in: window, keyboard: .wentToTab) { $0.selectSession(holder) }
            return
        }
        // A second agent on it would get in the way of the run's own.
        if let run = orchestrator.entries.first(where: { runConversations(of: $0.value, agentID: agent.id).contains(entry.id) })?.key,
           let tab = workspace.tab(showingRun: run) {
            changingSelection(in: window, keyboard: .wentToTab) { $0.selectTab(id: tab.id) }
            return
        }
        guard historyInterfaces(for: entry.id, agent: agent, keptHere: keptHere).contains(interface) else { return }
        let title = entry.hasTitle ? entry.title : nil
        if interface == .acp, let sessionID, workspace.session(id: sessionID)?.agent == kind,
           let chat = chat(of: sessionID), chat.isBlankForHistory {
            mutate {
                $0.updateSession(id: sessionID) {
                    $0.agentSessionID = entry.id
                    $0.agentTitle = title
                    $0.suggestedTitle = nil
                }
            }
            forgetTitleSuggestion(of: sessionID)
            // The chat starts again and loads the conversation, showing "Restoring Conversation"
            // meanwhile.
            restartSessionNow(sessionID)
            return
        }
        let siblings = worktree.sessions.filter { $0.agent == kind }
        let opened = Session(
            title: Session.numberedTitle(agent.displayName, among: siblings),
            agentTitle: title,
            agent: kind,
            agentSessionID: entry.id,
            interface: interface,
            // It can only be resumed where the list came from.
            runsOnThisMac: agent.capabilities.canWorkFromThisMac && worktree.path.isRemote ? keptHere : nil
        )
        let current = sessionID.flatMap { workspace.tab(showing: $0) }
        let pane = current.flatMap { workspace.pane(containingTab: $0.id) } ?? worktree.focusedPane
        changingSelection(in: window, keyboard: .wentToTab) {
            _ = $0.addSession(opened, to: worktree.id, pane: pane?.id)
            // Next to the tab it was opened from, not at the end of the pane.
            if let pane, let current, let index = pane.tabs.firstIndex(where: { $0.id == current.id }),
               let tab = $0.tab(showing: opened.id) {
                $0.moveTab(id: tab.id, toPane: pane.id, at: index + 1)
            }
            $0.selectSession(opened.id)
        }
    }
}

extension WindowModel {
    /// Opens History where it fits the focused tab: a ready chat shows its own agent's
    /// conversations in the panel over its composer, where the conversation is. Anything else,
    /// a terminal included, has no such place, so the command palette lists every agent's.
    func showHistory() {
        if let id = focusedSessionID, app.canShowChatHistory(for: id) {
            app.chat(of: id)?.showHistory()
        } else {
            presentHistory()
        }
    }
}
