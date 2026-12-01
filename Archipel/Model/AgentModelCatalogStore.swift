import AgentKit
import ChatUI
import Foundation
import Observation

/// What each agent offered when it was last asked, by agent id. Kept across launches, so the
/// pickers in Settings have their choices at once and are brought up to date in the background.
@Observable
final class AgentModelCatalogStore {
    private(set) var catalogs: [String: AgentModelCatalog]
    /// The agents being asked right now.
    private(set) var loading: Set<String> = []

    /// When each agent was last asked. What an agent offers changes with its updates, not by the
    /// minute, and each asking starts an agent and leaves an empty session in its history.
    @ObservationIgnored private var asked: [String: Date]
    @ObservationIgnored private var probes: [String: ChatSession] = [:]
    /// Nil in previews, which keep nothing.
    @ObservationIgnored private let defaults: UserDefaults?

    private static let key = "agents.modelCatalogs"
    private static let askedKey = "agents.modelCatalogs.asked"
    private static let freshness: TimeInterval = 24 * 60 * 60
    /// An agent waiting at a sign-in or a broken install must not keep a spinner turning forever.
    private static let patience: Duration = .seconds(45)

    init(defaults: UserDefaults?, catalogs: [String: AgentModelCatalog] = [:]) {
        self.defaults = defaults
        let stored = defaults?.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: AgentModelCatalog].self, from: $0) }
        self.catalogs = stored ?? catalogs
        asked = defaults?.dictionary(forKey: Self.askedKey) as? [String: Date] ?? [:]
    }

    /// Takes what a session that just started offers, so the chats the user opens keep this current.
    func remember(_ controls: [ChatControl], for agentID: String) {
        guard let catalog = AgentModelCatalog(controls: controls), catalogs[agentID] != catalog else { return }
        catalogs[agentID] = catalog
        defaults?.set(try? JSONEncoder().encode(catalogs), forKey: Self.key)
    }

    /// Asks the agent itself, in a session nobody sees and that is never sent a prompt.
    /// `makeChat` returns nil when asking is not possible or not worth it.
    func load(for agentID: String, makeChat: () async -> ChatSession?) async {
        // Only an answer is written down as asked. An agent that gave none, signed out for
        // instance, is left alone for this launch and asked again in the next.
        if let last = asked[agentID], Date.now.timeIntervalSince(last) < Self.freshness { return }
        asked[agentID] = .now
        loading.insert(agentID)
        defer { loading.remove(agentID) }
        guard let chat = await makeChat() else { return }
        probes[agentID] = chat
        let timeout = Task {
            try await Task.sleep(for: Self.patience)
            chat.cancelStart()
        }
        await chat.start()
        timeout.cancel()
        if chat.phase == .ready {
            remember(chat.controls, for: agentID)
            defaults?.set(asked.filter { catalogs[$0.key] != nil }, forKey: Self.askedKey)
        }
        probes[agentID] = nil
        await chat.shutDown(exitWithin: .seconds(3))
    }

    /// At app quit, when nothing else would end an agent that is still being asked.
    func terminateAll() {
        for chat in probes.values { chat.terminateNow() }
        probes = [:]
    }
}

extension AppModel {
    /// Brings the catalogs of the agents a run can use up to date. Fine to call whenever a view
    /// that picks from them appears: an agent that answered is not asked again for a day.
    func loadModelCatalogs() {
        for adapter in orchestratorAgents {
            Task { await loadModelCatalog(for: adapter) }
        }
    }

    private func loadModelCatalog(for adapter: any AgentAdapter) async {
        await modelCatalogs.load(for: adapter.id) {
            guard persistsRuns, let support = adapter.acp, let launcher = await chatLauncher(for: adapter) else { return nil }
            // Opening Settings is not a request to install anything. An adapter that is not there
            // yet is installed by the first chat, and that chat fills the catalog.
            if case .registry = support.launch, await launcher.installedVersion() == nil { return nil }
            // A folder of its own: an agent reads the instructions and settings of where it starts,
            // and none of the user's projects should be opened for a question about models.
            let folder = runsDirectory.deletingLastPathComponent().appending(path: "model-catalog", directoryHint: .isDirectory)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                return nil
            }
            return ChatSession(configuration: ChatSession.Configuration(
                launcher: launcher,
                workingDirectory: folder.path(percentEncoded: false),
                existingAgentSessionID: nil,
                clientInfo: Self.chatClientInfo
            ))
        }
    }
}
