import ACPKit
import AgentKit
import Foundation

/// Prepares an agent for a chat, on this Mac (`ChatLauncher`) or another machine
/// (`RemoteChatLauncher`).
public protocol ChatLaunching: Sendable {
    /// The agent's name as the user knows it, such as "Claude Code"; used in error messages.
    var agentName: String { get }
    var support: ACPSupport { get }
    /// Where the agent runs; nil for this Mac.
    var machine: UUID? { get }
    var machineName: String? { get }
    var registry: ACPRegistryStore { get }

    /// Works out what to start, installing the adapter first if no version of it is there. With
    /// `installing` false that throws `ChatLaunchError.adapterNotInstalled` instead.
    func resolve(installing: Bool, progress: @escaping @Sendable (ChatLauncher.Progress) -> Void) async throws -> ChatLaunch
}

extension ChatLaunching {
    /// The index fresh from the registry. A cached or bundled copy is no answer to "is there
    /// something newer", and could even name an older version than the one installed.
    func currentIndex() async throws(ChatLaunchError) -> ACPRegistryIndex {
        let result = await registry.index(maxAge: 0)
        guard result.source == .network else { throw .registryUnreachable }
        return result.index
    }

    func entry(in index: ACPRegistryIndex) throws(ChatLaunchError) -> ACPRegistryAgent {
        guard let entry = index.agent(id: support.registryID) else { throw .notInRegistry(agentName: agentName) }
        return entry
    }

    func distribution(of entry: ACPRegistryAgent, for platform: ACPPlatform?) throws(ChatLaunchError) -> ACPDistribution {
        guard let platform, let distribution = entry.distribution(for: platform) else {
            throw .unsupportedDistribution(agentName: agentName, machine: machineName)
        }
        return distribution
    }
}

extension ChatLauncher {
    public var machine: UUID? { nil }
    public var machineName: String? { nil }
}
