import Foundation
import RemoteFolderKit

/// What a machine has of the programs the app starts there.
public struct MachinePrograms: Equatable, Sendable {
    /// Adapter ids. A shell is always among them.
    public var agents: Set<String>
    public var hasGit: Bool
    /// Nil when there is no Claude, or it did not say.
    public var claudeVersion: String?

    public init(agents: Set<String>, hasGit: Bool, claudeVersion: String? = nil) {
        self.agents = agents
        self.hasGit = hasGit
        self.claudeVersion = claudeVersion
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
    /// Looks for the agents, and git, the way a session there would find them. One round trip, and
    /// another to ask Claude for its version, which decides what its settings may name.
    public func programs(on machine: UUID) async throws -> MachinePrograms {
        let agents = adapters.filter { !($0 is ShellAdapter) }
        let found = try await RemoteLoginShell.locate(["git"] + agents.map(\.executableName), on: machine).programs
        return MachinePrograms(
            agents: Set(agents.filter { found[$0.executableName] != nil }.map(\.id)).union(adapters.filter { $0 is ShellAdapter }.map(\.id)),
            hasGit: found["git"] != nil,
            claudeVersion: found["claude"] == nil ? nil : await claudeVersion(on: machine)
        )
    }

    private func claudeVersion(on machine: UUID) async -> String? {
        let command = RemoteCommand(RemoteLoginShell.pipedArgv(["claude", "--version"]), environment: ["TERM": "dumb"], timeout: .seconds(10))
        guard let output = try? await RemoteCommandRunners.run(command, on: machine), output.status == 0,
              let version = String(decoding: output.stdout, as: UTF8.self).split(whereSeparator: \.isWhitespace).first,
              version.wholeMatch(of: /\d+(\.\d+)+/) != nil
        else { return nil }
        return String(version)
    }
}
