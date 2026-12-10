import ACPKit
import AgentKit

/// What a terminal sign-in adds to the agent's own launch, in words for the user. The protocol
/// asks clients to show this, since the agent chose the arguments and variables and the user did
/// not. Only the names of variables are kept: a method may pass a token in one.
public struct TerminalSignInSummary: Sendable, Equatable {
    /// Appended to the agent's launch arguments, in order.
    public let arguments: [String]
    /// The variables the sign-in sets, sorted. Those `ChatLaunch.forTerminalAuth(_:)` refuses to
    /// set are left out, so this names exactly what is applied.
    public let variableNames: [String]

    public init(method: AuthMethod) {
        arguments = method.args
        variableNames = method.env.keys.filter { !ChatLaunch.isRestrictedAuthVariable($0) }.sorted()
    }

    /// One line such as `Adds --cli auth login and sets FOO, BAR`, the arguments quoted as a shell
    /// would need them. Nil when the method adds nothing.
    public var caption: String? {
        let added = arguments.map(ShellQuoting.quote).joined(separator: " ")
        let names = variableNames.joined(separator: ", ")
        switch (added.isEmpty, names.isEmpty) {
        case (true, true): return nil
        case (false, true): return String(localized: "Adds \(added)")
        case (true, false): return String(localized: "Sets \(names)")
        case (false, false): return String(localized: "Adds \(added) and sets \(names)")
        }
    }
}
