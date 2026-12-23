import Foundation
import RemoteFolderKit

/// What a machine has of the programs the app starts there.
public struct MachinePrograms: Equatable, Sendable {
    /// Adapter ids. A shell is always among them.
    public var agents: Set<String>
    public var hasGit: Bool
}

extension AgentRegistry {
    /// Looks for the agents, and git, the way a session there would find them. One round trip.
    public func programs(on machine: UUID) async throws -> MachinePrograms {
        let agents = adapters.filter { !($0 is ShellAdapter) }
        let found = try await RemoteLoginShell.locate(["git"] + agents.map(\.executableName), on: machine).programs
        return MachinePrograms(
            agents: Set(agents.filter { found[$0.executableName] != nil }.map(\.id)).union(adapters.filter { $0 is ShellAdapter }.map(\.id)),
            hasGit: found["git"] != nil
        )
    }
}
