import ACPKit
import ArchipelCore
import Foundation

extension MCPServer {
    /// The wire form of a server the user defined, with its secret `values` filled in. Nil when it
    /// should not be sent: switched off, invalid, or with arguments that do not split. Duplicate
    /// names are the caller's to settle, since they depend on the rest of the list.
    public init?(_ config: MCPServerConfig, values: [MCPServerConfig.Variable.ID: String]) {
        guard config.isEnabled, !config.problems(among: []).contains(where: { $0.severity == .error }) else { return nil }
        let name = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Validation already rejects names with whitespace, so these need no trimming.
        let pairs = config.variables.map { NameValue(name: $0.name, value: values[$0.id] ?? "") }
        switch config.transport {
        case .stdio:
            guard let args = config.splitArguments else { return nil }
            // An empty environment value is a legitimate setting, unlike an empty header.
            self = .stdio(
                name: name,
                command: config.command.trimmingCharacters(in: .whitespacesAndNewlines),
                args: args,
                env: pairs
            )
        case .http, .sse:
            let url = config.url.trimmingCharacters(in: .whitespacesAndNewlines)
            // A header with no value is an unfilled form field, not a request for an empty header.
            let headers = pairs.filter { !$0.value.isEmpty }
            self = config.transport == .http
                ? .http(name: name, url: url, headers: headers)
                : .sse(name: name, url: url, headers: headers)
        }
    }
}
