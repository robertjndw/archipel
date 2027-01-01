import ACPKit
import AgentKit
import ArchipelCore
import ChatUI
import Foundation
import RemoteFolderKit
import RemoteKit
import TerminalKit

/// Chats whose agent runs on another machine. It goes on while Archipel is closed, and the chat finds
/// it again through what `RemoteChatAgent` keeps on this Mac.
extension AppModel {
    /// The counterpart of `launchChat`, called by `launchRemotely` once the machine is known.
    func launchRemoteChat(_ id: Session.ID, on machine: Machine, in worktree: Worktree, launch: Int?) {
        guard let session = workspace.session(id: id), let launcher = remoteChatLauncher(for: session.agent.adapter, on: machine) else {
            return failRemotely(id, String(localized: "This agent can't run as a chat."))
        }
        guard !keepsClaudeHere(session, on: machine) else {
            return failRemotely(id, String(localized: "Claude runs on this Mac for \(machine.name), and that only works in a terminal. Switch this session to a terminal, or change where Claude runs in Settings."))
        }
        let connection = remoteMachines.connection(to: machine)
        guard let remote = connection.remote else { return failRemotely(id, String(localized: "\(machine.name) isn't connected.")) }
        // Its conversation is on the machine from here on, also when it goes on in a terminal.
        if session.agent.adapter.capabilities.canWorkFromThisMac, session.runsOnThisMac != false {
            mutate { $0.updateSession(id: id) { $0.runsOnThisMac = false } }
        }
        SidebarTips.chatOpened()
        // Launched only once there is a machine to launch on, or a chat that waits for one counts as working.
        forgetActivity(of: id)
        ensureLive(id).process.remote = RemoteSessionState(machine: machine.id, isChat: true)
        remoteMachines.connect(machine, asking: false)
        Task { [self] in
            await waitForStoppingChat(of: id)
            guard launch == live(id)?.launchGeneration, chat(of: id) == nil, terminal(of: id) == nil, let session = workspace.session(id: id) else { return }
            var configuration = chatOpener.configuration(
                for: .conversation(
                    folder: ChatHistory.agentFolder(worktree.path.path(percentEncoded: false)), resuming: session.agentSessionID, mcpServers: { [] }
                ),
                launcher: launcher
            )
            let resolve = configuration.resolveLaunch
            configuration.resolveLaunch = { [weak self] progress in
                guard let self else { throw CancellationError() }
                return try await whenConnected(connection) {
                    await self.chatLaunches(id)
                    return try await resolve(progress)
                }
            }
            if session.agent.adapter.acp?.deviceSignInArguments != nil {
                let name = session.agent.adapter.displayName
                configuration.signInMethods = { _ in [Self.deviceSignIn(to: name)] }
            }
            RemoteChatAgent(chat: id, on: remote, journals: remoteChatsDirectory).configure(&configuration)
            let chat = ChatSession(configuration: configuration)
            chat.onEvent = { [weak self, weak chat] event in
                guard let self, let chat, self.chat(of: id) === chat else { return }
                receive(event, for: id)
                if case .agent = event { lookSoon(afterReportOf: id) }
            }
            ensureLive(id).process.chat = chat
            unsentPrompts.give(to: chat, of: id)
            deliverPendingReview(to: id)
            await chat.start()
        }
    }

    /// Not for an agent that replaces one of the same chat, whose turn may be what brought this about.
    private func chatLaunches(_ id: Session.ID) {
        if chat(of: id) != nil, activity(for: id).status == .notStarted { apply(.launched, to: id) }
    }

    func remoteChatLauncher(for adapter: any AgentAdapter, on machine: Machine) -> RemoteChatLauncher? {
        guard let sources = chatAgents, let support = adapter.acp else { return nil }
        return RemoteChatLauncher(
            agentName: adapter.displayName, support: support, executableName: adapter.executableName,
            machine: machine.id, machineName: machine.name, registry: sources.registry, installer: sources.remoteInstaller
        )
    }

    /// An offline machine is something to wait for. Only what goes wrong with a connection that holds
    /// is worth showing.
    func whenConnected(_ connection: MachineConnection, _ work: @Sendable () async throws -> ChatLaunch) async throws -> ChatLaunch {
        let id = connection.machine.id
        while true {
            for await system in Observations({ connection.system }) where system != nil { break }
            try Task.checkCancellation()
            // Registered a moment after the connection is there.
            guard let registration = RemoteCommandRunners.registration(of: id) else {
                try await Task.sleep(for: .milliseconds(20))
                continue
            }
            do {
                return try await work()
            } catch let error as ChatLaunchError {
                guard case .machineFailed = error else { throw error }
                // What was asked fails a moment before the machine counts as disconnected.
                try await Task.sleep(for: .milliseconds(300))
                if connection.system != nil, RemoteCommandRunners.registration(of: id) == registration { throw error }
            }
        }
    }

    // MARK: Agents nobody waits for

    /// Every session there is, for telling which chats are left over. Nil when the workspace may be
    /// missing some: an empty one probably could not be read, one that can't be saved stands in for the
    /// real one, and a damaged one that was set aside may still be put back.
    var everyKnownChat: Set<Session.ID>? {
        let known = workspace.allSessionIDs
        return known.isEmpty || !canSave || store.hasRecentBackup() ? nil : known
    }

    /// Takes up the chats whose agents went on working, on screen or not, so that their rows say how far
    /// they are. Then ends agents of tabs that were closed while the machine was offline, and terminals
    /// that belong to no tab.
    func machineHasChats(_ id: Machine.ID) {
        let sessions = workspace.allWorktrees.filter { $0.path.machineID == id }.flatMap(\.sessions)
        for session in sessions where RemoteChatAgent.hasJournal(of: session.id, in: remoteChatsDirectory) { ensureRunning(session.id) }
        // What the agents of a run were doing ended with the app either way.
        let known = everyKnownChat
        guard !sweptMachines.contains(id), let machine = remoteMachines.machine(id), let remote = remoteMachines.connection(to: machine).remote else { return }
        sweptMachines.insert(id)
        Task {
            do {
                try await RemoteChatAgent.endStrays(on: remote, keeping: known)
                try await endStrayTerminals(on: remote, id)
            } catch { sweptMachines.remove(id) }
        }
    }

    /// They are left behind when the app crashes, or when a tab is closed that was never saved. Without the
    /// socket another Archipel is running with this support folder, and they may be of tabs only it knows.
    private func endStrayTerminals(on remote: RemoteMachine, _ machine: Machine.ID) async throws {
        guard canSave, ownsHookSocket else { return }
        let found = try await remote.sessions()
        // Only after the list has arrived, so tabs opened in the meantime are included.
        let tabs = everyKnownChat
        let signIns = Set(sessions(with: \.signIn).compactMap(\.part.remote?.session))
        for session in found where session.isStrayTerminal(tabs: tabs, signIns: signIns) { remoteMachines.endSession(session.id, on: machine) }
    }

    // MARK: Side work

    /// For the history of conversations on a machine, when no chat of the agent there is open.
    func remoteHistoryService(for adapter: any AgentAdapter, on id: Machine.ID) async throws -> ChatAgentService? {
        guard settings.remoteMachinesEnabled, let machine = remoteMachines.machine(id), let launcher = remoteChatLauncher(for: adapter, on: machine),
              let remote = remoteMachines.connection(to: machine).remote, remoteMachines.connection(to: machine).system != nil
        else { throw RemoteCommandError.notConnected }
        var configuration = try await chatOpener.service(for: .history, launcher: launcher).configuration
        configuration.connect = RemoteChatAgent.errand(on: remote)
        return ChatAgentService(configuration: configuration)
    }

    // MARK: Signing in

    private nonisolated static let deviceSignInID = "archipel.device"

    /// In place of methods that open a browser where the agent runs, which here is the wrong screen.
    private nonisolated static func deviceSignIn(to agentName: String) -> AuthMethod {
        AuthMethod(id: deviceSignInID, name: String(localized: "Sign In to \(agentName)"), type: .terminal)
    }

    /// The sign-in's terminal over there. `chat` has asked for it.
    func remoteSignIn(_ method: AuthMethod, launch: ChatLaunch, on machine: Machine, for id: Session.ID) throws -> (terminal: TerminalSession, run: RemoteSignIn) {
        guard let terminalApp, let place = workspace.worktree(containing: id).flatMap({ RemotePath($0.path) }),
              let adapter = workspace.session(id: id)?.agent.adapter
        else { throw RemoteCommandError.notConnected }
        let argv: [String]
        if method.id == Self.deviceSignInID, let arguments = adapter.acp?.deviceSignInArguments,
           let command = launch.machineTerminalArguments(runningCLI: adapter.executableName, arguments) {
            argv = command
        } else if let arguments = launch.machineTerminalArguments {
            argv = arguments
        } else {
            throw RemoteFolderError()
        }
        let relay = try RemoteTerminalRelay(program: Bundle.main.bundleURL.appending(path: "Contents/Helpers/archipel-relay"))
        let terminal = try terminalApp.makeSession(.init(
            workingDirectory: FileManager.default.homeDirectoryForCurrentUser,
            command: relay.command, environment: relay.environment, waitAfterCommand: true, isRemote: true
        ))
        let request = RemoteSessionRequest(
            id: UUID().uuidString.lowercased(), kind: .terminal, argv: argv, folder: place.absolutePath,
            environment: launch.machineEnvironment, theme: terminalTheme, note: RemoteSession.signInNote
        )
        let connection = remoteMachines.connection(to: machine)
        let task = Task { [weak self] in
            do {
                guard let remote = connection.remote else { throw RemoteError.notConnected }
                try await remote.createSession(request)
                let shown = try await remote.attachTerminal(request.id, size: try await relay.size(), theme: self?.terminalTheme)
                guard !Task.isCancelled else { return shown.detach() }
                relay.show(shown)
            } catch {
                guard !Task.isCancelled, let self, signIn(of: id)?.terminal === terminal else { return }
                endSignIn(of: id)
                chat(of: id)?.showHostNotice(String(localized: "Couldn't open a terminal to sign in. \(error.localizedDescription)"))
            }
        }
        return (terminal, RemoteSignIn(machine: machine.id, session: request.id, relay: relay, task: task))
    }

    /// Nobody can finish a sign-in after the app has quit, and on a machine it would wait forever. Blocks
    /// for up to `limit` in all. What a machine doesn't end in time is ended with the next connection.
    func endSignInsBeforeQuitting(limit: Duration = .seconds(1)) {
        let runs = sessions(with: \.signIn)
        let start = ContinuousClock.now
        let remotes = Dictionary(grouping: runs.compactMap(\.part.remote), by: \.machine)
        for run in runs { endSignIn(of: run.id) }
        for (machine, runs) in remotes {
            remoteMachines.connections[machine]?.remote?.endSessionsBlocking(runs.map(\.session), limit: max(.zero, limit - (ContinuousClock.now - start)))
        }
    }

    func endRemoteSignIn(_ run: RemoteSignIn) {
        run.task.cancel()
        run.relay.stop()
        remoteMachines.endSession(run.session, on: run.machine)
    }
}

/// What a sign-in on another machine leaves to clean up.
struct RemoteSignIn {
    let machine: Machine.ID
    let session: String
    let relay: RemoteTerminalRelay
    let task: Task<Void, Never>
}
