import AgentKit
import Foundation

/// Running a launch in a terminal instead of as a chat's child process, as a terminal sign-in
/// does.
extension ChatLaunch {
    /// The launch as one line for a shell.
    public var shellCommandLine: String {
        ([executable.path(percentEncoded: false)] + arguments).map(ShellQuoting.quote).joined(separator: " ")
    }

    /// The variables for a terminal running this launch, which inherits `inherited` and can only
    /// add to it. The result matches what a chat's agent gets (`ChatAgentConnection`): this
    /// launch's variables over the inherited ones, without Archipel's own. Those are emptied,
    /// since they cannot be removed: an Archipel started from one of its own tabs has that tab's
    /// in its environment, and the agent's hooks would take the command for a session of it. The
    /// hook helper and Claude's user hook ignore empty ones.
    public func terminalEnvironment(inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var result: [String: String] = [:]
        for name in inherited.keys where name.hasPrefix("ARCHIPEL_") { result[name] = "" }
        // What the hooks go by, so emptied whether or not the app has them.
        result["ARCHIPEL_SESSION_ID"] = ""
        result["ARCHIPEL_SOCKET"] = ""
        for (name, value) in environment where !name.hasPrefix("ARCHIPEL_") { result[name] = value }
        return result
    }
}
