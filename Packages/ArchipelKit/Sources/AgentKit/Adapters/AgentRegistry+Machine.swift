import Foundation
import RemoteFolderKit

/// What a machine has of the programs the app starts there.
public struct MachinePrograms: Equatable, Sendable {
    /// Adapter ids. A shell is always among them.
    public var agents: Set<String>
    public var hasGit: Bool

    public init(agents: Set<String>, hasGit: Bool) {
        self.agents = agents
        self.hasGit = hasGit
    }
}

/// The agents that can be started, here and on the machines.
public struct AgentAvailability: Equatable, Sendable {
    /// Adapter ids.
    public var onThisMac: Set<String>
    /// What each machine answered the last time it was asked.
    public var onMachines: [UUID: MachinePrograms] = [:]

    public init(onThisMac: Set<String>) { self.onThisMac = onThisMac }

    /// `machine` is nil for this Mac. A machine that has not answered yet may have any of them, and
    /// starting one that is missing says so.
    public func has(_ agent: String, on machine: UUID?) -> Bool {
        guard let machine else { return onThisMac.contains(agent) }
        return onMachines[machine]?.agents.contains(agent) ?? true
    }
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
