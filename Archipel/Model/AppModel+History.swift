import ACPKit
import AgentKit
import ArchipelCore
import ChatUI
import Foundation

/// The agents' earlier conversations, one list per agent and worktree, shared by the chat tabs of
/// that agent in that worktree. Held in memory only, and fetched only when the user looks.
@MainActor
final class ChatHistories {
    struct Key: Hashable {
        var agentID: String
        /// The worktree's path, standardized, so two spellings of one folder share a list.
        var path: String
    }

    final class Entry {
        let model: ChatHistory
        /// The one request in flight for this list.
        var task: Task<Void, Never>?
        /// Where the next page comes from. A cursor is only good for the agent process that gave
        /// it out, so it is kept with the chat whose connection asked.
        var cursor: (chat: ChatSession, value: String)?

        init(model: ChatHistory) {
            self.model = model
        }
    }

    private var entries: [Key: Entry] = [:]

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

    // MARK: Lists

    /// The list the chat tab of `sessionID` shows, made on first use. Nil for a session that is
    /// not a chat of an agent with chat support.
    func chatHistory(forSession sessionID: Session.ID) -> ChatHistory? {
        guard let key = historyKey(for: sessionID) else { return nil }
        return historyEntry(for: key).model
    }

    private func historyKey(for sessionID: Session.ID) -> ChatHistories.Key? {
        guard let session = workspace.session(id: sessionID), session.effectiveInterface == .acp,
              session.agent.adapter.acp != nil, let worktree = workspace.worktree(containing: sessionID)
        else { return nil }
        return ChatHistories.Key(agentID: session.agent.rawValue, path: Self.historyPath(worktree.path))
    }

    private static func historyPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private func historyEntry(for key: ChatHistories.Key) -> ChatHistories.Entry {
        chatHistories.entry(for: key) {
            let model = ChatHistory()
            model.performDelete = { [weak self] id in
                await self?.deleteConversation(id, key: key)
            }
            return model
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

    /// Whether Conversation History… can open for the session: a chat on screen whose agent lists
    /// its conversations.
    func canShowHistory(for sessionID: Session.ID) -> Bool {
        guard let chat = chats[sessionID], chat.canShowHistory, chat.canListSessions,
              let history = chatHistory(forSession: sessionID)
        else { return false }
        return history.isSupported
    }

    func showHistory(for sessionID: Session.ID) {
        guard canShowHistory(for: sessionID) else { return }
        chats[sessionID]?.showHistory()
    }

    /// The conversation ids held by sessions of the agent, in the workspace or in a chat that has
    /// not confirmed its id yet.
    private func openConversations(ofAgent agentID: String) -> Set<String> {
        var open = Set(workspace.allSessions.lazy.filter { $0.agent.rawValue == agentID }.compactMap(\.agentSessionID))
        for (id, chat) in chats where workspace.session(id: id)?.agent.rawValue == agentID {
            if let conversation = chat.agentSessionID { open.insert(conversation) }
        }
        return open
    }

    /// A ready chat of the agent that can list conversations, the asking tab's own first. Its
    /// connection is open already, so asking it costs nothing.
    private func liveHistoryChat(for key: ChatHistories.Key, preferring sessionID: Session.ID?) -> ChatSession? {
        if let sessionID, let own = chats[sessionID], own.phase.isReady, own.canListSessions { return own }
        return chats.first { id, chat in
            chat.phase.isReady && chat.canListSessions && workspace.session(id: id)?.agent.rawValue == key.agentID
        }?.value
    }

    // MARK: Fetching

    /// Fetches the list unless the one held is fresh or a fetch is already under way. A welcome
    /// only ever asks a chat that is connected, so a new tab never starts a second agent process
    /// for its list; the panel may start one, without installing anything, when no chat of the
    /// agent is ready to ask.
    func refreshHistory(for sessionID: Session.ID, trigger: ChatHistory.Trigger) {
        guard let key = historyKey(for: sessionID), let session = workspace.session(id: sessionID),
              let worktree = workspace.worktree(containing: sessionID)
        else { return }
        let entry = historyEntry(for: key)
        let history = entry.model
        // Cheap, and tabs open and close between fetches.
        history.openConversations = openConversations(ofAgent: key.agentID)
        guard entry.task == nil, history.isSupported, history.needsRefresh(for: trigger, at: .now) else { return }
        let cwd = ChatHistory.agentFolder(worktree.path.path(percentEncoded: false))
        let agentName = session.agent.adapter.displayName
        let live = liveHistoryChat(for: key, preferring: sessionID)
        if live == nil, trigger == .welcome { return }
        history.beginLoading()
        entry.task = Task { [weak self] in
            defer { entry.task = nil }
            do {
                if let live {
                    let page = try await live.listSessions(cwd: cwd, cursor: nil)
                    history.canDelete = live.canDeleteSessions
                    entry.cursor = page.nextCursor.map { (live, $0) }
                    history.receive(ChatHistory.records(from: page.sessions, in: cwd), hasMore: entry.cursor != nil, replacing: true, at: .now)
                } else {
                    guard let self, let service = await self.historyService(for: session.agent.adapter) else {
                        history.fail(.unsupported)
                        return
                    }
                    let sessions = try await service.sessions(in: cwd, pageLimit: Self.historyServicePageLimit)
                    // The service's process is gone by now, and its cursors with it, so what it
                    // fetched is all there is to page through.
                    entry.cursor = nil
                    history.receive(ChatHistory.records(from: sessions, in: cwd), hasMore: false, replacing: true, at: .now)
                }
            } catch {
                history.fail(ChatHistory.failure(for: error, agentName: agentName))
            }
        }
    }

    /// The next page, through the chat that handed out the cursor. A chat that has since been
    /// replaced or restarted cannot continue it, so the list starts over.
    func loadMoreHistory(for sessionID: Session.ID) {
        guard let key = historyKey(for: sessionID), let entry = chatHistories.existing(key), entry.task == nil,
              let worktree = workspace.worktree(containing: sessionID),
              let agentName = workspace.session(id: sessionID)?.agent.adapter.displayName
        else { return }
        let history = entry.model
        guard history.hasMore, let cursor = entry.cursor else { return }
        let isLive = chats.values.contains { $0 === cursor.chat } && cursor.chat.phase.isReady && cursor.chat.canListSessions
        guard isLive else {
            entry.cursor = nil
            refreshHistory(for: sessionID, trigger: .retry)
            return
        }
        let cwd = ChatHistory.agentFolder(worktree.path.path(percentEncoded: false))
        history.beginLoading()
        entry.task = Task {
            defer { entry.task = nil }
            do {
                let page = try await cursor.chat.listSessions(cwd: cwd, cursor: cursor.value)
                // An agent that hands back the cursor it was given would page forever.
                entry.cursor = page.nextCursor.flatMap { $0 == cursor.value ? nil : (cursor.chat, $0) }
                history.receive(ChatHistory.records(from: page.sessions, in: cwd), hasMore: entry.cursor != nil, replacing: false, at: .now)
            } catch {
                history.fail(ChatHistory.failure(for: error, agentName: agentName))
            }
        }
    }

    /// A connection to the agent for when no chat of it is ready. Starts the adapter that is
    /// installed already in a folder of its own: the worktree goes in the request as `cwd`, so
    /// nothing needs to start where the user's project and its agent instructions are.
    private func historyService(for adapter: any AgentAdapter) async -> ChatAgentService? {
        guard let launcher = await chatLauncher(for: adapter) else { return nil }
        let folder = runsDirectory.deletingLastPathComponent().appending(path: "agent-history", directoryHint: .isDirectory)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return nil }
        return ChatAgentService(configuration: ChatSession.Configuration(
            launcher: launcher,
            workingDirectory: folder.path(percentEncoded: false),
            clientInfo: Self.chatClientInfo,
            // Looking at a list is no reason to download an adapter; one never installed has
            // no conversations to show.
            installsAdapter: false
        ))
    }

    /// Asks the agent to delete a conversation; returns what to tell the user when it could not.
    private func deleteConversation(_ id: String, key: ChatHistories.Key) async -> String? {
        let adapter = AgentKind(rawValue: key.agentID).adapter
        // A tab may have opened it during the undo window.
        guard !openConversations(ofAgent: key.agentID).contains(id) else { return "This conversation is open in a tab." }
        let live = chats.first { sessionID, chat in
            chat.phase.isReady && chat.canDeleteSessions && chat.agentSessionID != id
                && workspace.session(id: sessionID)?.agent.rawValue == key.agentID
        }?.value
        do {
            if let live {
                try await live.deleteSession(id: id)
            } else {
                guard let service = await historyService(for: adapter) else { return "\(adapter.displayName) can't delete conversations." }
                try await service.delete(id)
            }
            return nil
        } catch {
            switch ChatHistory.failure(for: error, agentName: adapter.displayName) {
            case .unsupported:
                chatHistories.existing(key)?.model.canDelete = false
                return "\(adapter.displayName) can't delete conversations."
            case .cancelled, .nothingToList:
                return "The conversation could not be deleted."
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

    /// Shows a conversation from the history: the tab that has it already, else this chat when it
    /// has nothing to lose, else a new chat tab beside this one. A conversation the agent no longer
    /// has opens as a new one, saying the earlier messages are not available.
    func openConversation(_ entry: ChatHistory.Entry, from sessionID: Session.ID) {
        guard let session = workspace.session(id: sessionID), let worktree = workspace.worktree(containing: sessionID) else { return }
        if let holder = workspace.session(agent: session.agent, agentSessionID: entry.id, preferring: worktree.id) {
            changingSelection { $0.selectSession(holder.id) }
            return
        }
        // A chat that has not confirmed its conversation yet is in no session record.
        if let holder = chats.first(where: { id, chat in
            chat.agentSessionID == entry.id && workspace.session(id: id)?.agent == session.agent
        })?.key {
            changingSelection { $0.selectSession(holder) }
            return
        }
        let title = entry.hasTitle ? entry.title : nil
        if let chat = chats[sessionID], chat.isBlankForHistory {
            mutate {
                $0.updateSession(id: sessionID) {
                    $0.agentSessionID = entry.id
                    $0.agentTitle = title
                }
            }
            // The chat starts again and loads the conversation, showing "Restoring Conversation"
            // meanwhile.
            restartSessionNow(sessionID)
            return
        }
        let adapter = session.agent.adapter
        let siblings = worktree.sessions.filter { $0.agent == session.agent }
        let opened = Session(
            title: Session.numberedTitle(adapter.displayName, among: siblings),
            agentTitle: title,
            agent: session.agent,
            agentSessionID: entry.id,
            interface: .acp
        )
        let current = workspace.tab(showing: sessionID)
        let pane = current.flatMap { workspace.pane(containingTab: $0.id) }
        changingSelection {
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
