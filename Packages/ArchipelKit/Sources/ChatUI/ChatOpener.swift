import ACPKit
import AgentKit
import Foundation
import RemoteFolderKit

/// Turns "this agent, for this purpose" into a chat configuration or an agent service.
///
/// The agent comes as the `ChatLauncher` the owner built for it; how to start the process is the
/// launcher's business. Everything else an agent's `ACPSupport` decides about a chat, and every
/// way the purposes differ, is decided here, so callers cannot drift apart:
///
/// - Only a conversation or a run installs the agent's adapter. Side work (`modelProbe`, `suggestion`,
///   `history`, `account`) never downloads one: nothing the user asked a chat for would justify it.
/// - Side work runs in a folder of its own under `scratchRoot`, never in a user's project: an
///   agent reads the instructions and settings of where it starts, and none of the user's
///   projects should be opened for a question about models or a sign-out.
/// - An agent only starts on the machine its folder is on. Model lists and suggestions are for this
///   Mac's agents alone, whatever folder they are about, which is why they take a `ChatLauncher`.
/// - An agent on another machine is given none of the user's MCP servers. They are set up for this
///   Mac: their commands name programs here, and their secrets were entered for use here.
/// - Subagents are advertised only to a conversation, and only when the agent's adapter is known
///   to expose them (`ACPSupport.exposesSubagents`).
/// - A session nobody looks at (`modelProbe`, `suggestion`) and a service advertise no optional
///   features.
public struct ChatOpener: Sendable {
    /// What a chat session is opened for.
    public enum Purpose: Sendable {
        /// A conversation the user has in a tab, in `folder`, restoring `resuming` when given.
        /// `mcpServers` is asked at each attempt to open a session.
        case conversation(folder: String, resuming: String?, mcpServers: @Sendable () async -> [MCPServer])
        /// One role of an orchestrator run. `ChatRunRuntime` further withholds what nobody
        /// watching a run could answer, by role.
        case run(folder: String, resuming: String?, mcpServers: @Sendable () async -> [MCPServer])
    }

    /// Work for which the agent is started without a chat, through `ChatAgentService`.
    public enum Errand: Sendable {
        /// Listing or deleting conversations. The project goes into the request as `cwd`, so the
        /// agent itself never needs to start there.
        case history
        /// Signing out.
        case account
    }

    public var clientInfo: Implementation
    /// Where side work gets its folders. The owner's; created on demand.
    public var scratchRoot: URL
    /// Lists a folder's files for @ mentions in conversations and runs on this Mac; asks git when the
    /// init is given nil. On another machine git there is always asked. See `ChatSession.Configuration.listFiles`.
    public var listFiles: @Sendable (_ folder: URL) async throws -> [String]
    /// Starts the process. Tests swap it for a scripted agent.
    public var connect: ChatAgentConnector

    public init(
        clientInfo: Implementation,
        scratchRoot: URL,
        listFiles: (@Sendable (_ folder: URL) async throws -> [String])? = nil,
        connect: @escaping ChatAgentConnector = ChatAgentConnection.spawn
    ) {
        self.clientInfo = clientInfo
        self.scratchRoot = scratchRoot
        self.listFiles = listFiles ?? WorktreeFileIndex.gitFiles
        self.connect = connect
    }

    /// Images pasted into the chats of conversations and runs.
    public var pastedImages: PastedImages { PastedImages(folder: scratchRoot.appending(path: "pasted-images", directoryHint: .isDirectory)) }

    // MARK: Opening

    /// A chat the user or a run will talk to. Synchronous, so an owner can build it between its
    /// last staleness check and storing the chat without a suspension in between.
    public func configuration(for purpose: Purpose, launcher: some ChatLaunching) -> ChatSession.Configuration {
        let folder: String, resuming: String?, mcpServers: @Sendable () async -> [MCPServer], features: ClientFeatures
        switch purpose {
        case let .conversation(conversationFolder, conversationID, servers):
            (folder, resuming, mcpServers) = (conversationFolder, conversationID, servers)
            // An adapter that is told it may show subagents as sessions of their own, but does
            // not do so the way the protocol describes, may stop reporting them the way the chat
            // shows them without it.
            features = launcher.support.exposesSubagents ? ClientFeatures.chat.union(.subagents) : .chat
        case let .run(runFolder, runConversationID, servers):
            (folder, resuming, mcpServers) = (runFolder, runConversationID, servers)
            // Never subagents: a run reads its result from the turn, so they stay inside the agent.
            features = .chat
        }
        var configuration = sessionConfiguration(launcher: launcher, folder: folder, resuming: resuming, installsAdapter: true)
        configuration.features = features
        configuration.pastedImages = pastedImages
        if !configuration.folder.isRemote {
            configuration.mcpServers = mcpServers
            configuration.listFiles = listFiles
        }
        return configuration
    }

    /// A session nobody sees and that is never sent a prompt, for reading what models the agent
    /// offers. Nil when its adapter is not installed, or no scratch folder could be made.
    public func modelProbe(launcher: ChatLauncher) async -> ChatSession.Configuration? {
        // Opening Settings is not a request to install anything. An adapter that is not there
        // yet is installed by the first chat, and that chat fills the catalog.
        if case .registry = launcher.support.launch, await launcher.installedVersion() == nil { return nil }
        guard let folder = try? scratchFolder("model-catalog") else { return nil }
        // Installing stays on past this check: an installed adapter the launcher cannot reuse is
        // installed afresh, as for a chat, where side work would fail instead.
        return sessionConfiguration(launcher: launcher, folder: folder, resuming: nil, installsAdapter: true)
    }

    /// A session nobody sees that is asked one question and closed, for a suggestion
    /// (`ChatOneShots`). Nil when the agent cannot start without installing something first, or
    /// no scratch folder could be made.
    ///
    /// Its folder is shared by every suggestion and belongs to no project, so the agent loads no
    /// project's instructions or settings, and the session shows up in none of Archipel's
    /// per-project history lists. It advertises no optional features: there is nobody to answer
    /// a question, and a suggestion has no use for subagents.
    public func suggestion(launcher: ChatLauncher) async -> ChatSession.Configuration? {
        guard await Self.missingPart(of: launcher) == nil, let folder = try? scratchFolder("suggestions") else { return nil }
        // A suggestion has seconds to arrive, which no download fits in. Never installing also
        // means a suggestion cannot be the reason an adapter lands on the Mac.
        return sessionConfiguration(launcher: launcher, folder: folder, resuming: nil, installsAdapter: false)
    }

    /// What keeps the agent from starting without an install first, nil when nothing does. Reads
    /// only what is on disk, so it is cheap enough to ask whenever Settings appears.
    public static func missingPart(of launcher: ChatLauncher) async -> ChatLaunchError? {
        switch launcher.support.launch {
        case .cli:
            launcher.cliPath == nil ? .cliNotInstalled(agentName: launcher.agentName) : nil
        case .registry:
            await launcher.installedVersion() == nil ? .adapterNotInstalled(agentName: launcher.agentName) : nil
        }
    }

    /// Starts the agent for `errand` only. Throws when its scratch folder could not be made.
    public func service(for errand: Errand, launcher: ChatLauncher) throws -> ChatAgentService {
        let folder = switch errand {
        case .history: try scratchFolder("agent-history")
        case .account: try scratchFolder("agent-account")
        }
        // Looking at a list or signing out is no reason to download an adapter: one never
        // installed has no conversations to show and holds no sign-in.
        return ChatAgentService(configuration: sessionConfiguration(launcher: launcher, folder: folder, resuming: nil, installsAdapter: false))
    }

    /// The same on another machine: its conversations, its sign-in. Throws `ChatLaunchError`.
    public func service(for errand: Errand, launcher: RemoteChatLauncher) async throws -> ChatAgentService {
        let name = switch errand {
        case .history: "history"
        case .account: "account"
        }
        let folder = try await launcher.scratchFolder(name)
        return ChatAgentService(configuration: sessionConfiguration(launcher: launcher, folder: folder, resuming: nil, installsAdapter: false))
    }

    // MARK: What the agent's support allows

    /// Whether a chat of the agent runs the user's own CLI, directly or through its adapter. Only
    /// then is a CLI chosen in Settings that is missing a reason not to start.
    public static func runsUsersCLI(_ support: ACPSupport) -> Bool {
        switch support.launch {
        case .cli: true
        case .registry(let cliExecutableVariable): cliExecutableVariable != nil
        }
    }

    /// Whether a session can move between terminal and chat. An agent that keeps separate
    /// conversations in each can only switch while there is none to carry over.
    public static func canCarryConversation(of support: ACPSupport, hasConversation: Bool) -> Bool {
        support.sharesConversationIDs || !hasConversation
    }

    // MARK: Building

    /// With `installsAdapter` false an adapter that is not installed yet is not installed either,
    /// and starting fails with `ChatLaunchError.adapterNotInstalled`.
    private func sessionConfiguration(launcher: some ChatLaunching, folder: String, resuming: String?, installsAdapter: Bool) -> ChatSession.Configuration {
        var configuration = ChatSession.Configuration(
            agentName: launcher.agentName,
            workingDirectory: folder,
            existingAgentSessionID: resuming,
            clientInfo: clientInfo,
            resolveLaunch: { progress in
                let place = ChatFolder(folder)
                guard place.isRemote == (launcher.machine != nil), place.machine == launcher.machine else { throw RemoteFolderError() }
                return try await launcher.resolve(installing: installsAdapter, progress: progress)
            },
            connect: connect
        )
        configuration.rendersTerminalOutput = launcher.support.rendersTerminalOutput
        return configuration
    }

    private func scratchFolder(_ name: String) throws -> String {
        let folder = scratchRoot.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.path(percentEncoded: false)
    }
}
