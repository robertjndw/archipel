import ACPKit
import Foundation
import Observation

/// What each agent said it can do when a chat of it last started, by agent id. Kept across launches
/// so Settings can warn about a server an agent will not get without starting one.
@Observable
final class AgentChatFacts {
    struct Facts: Codable, Equatable, Sendable {
        var acceptsMCPHTTP: Bool
        var acceptsMCPSSE: Bool
        var canLogOut: Bool
        var canListSessions: Bool

        init(_ capabilities: AgentCapabilities) {
            acceptsMCPHTTP = capabilities.mcpCapabilities.http
            acceptsMCPSSE = capabilities.mcpCapabilities.sse
            canLogOut = capabilities.auth.logout
            canListSessions = capabilities.sessionCapabilities.list
        }
    }

    private(set) var facts: [String: Facts]
    /// Nil in previews, which keep nothing.
    @ObservationIgnored private let defaults: UserDefaults?

    private static let key = "agents.chatFacts"

    init(defaults: UserDefaults?, facts: [String: Facts] = [:]) {
        self.defaults = defaults
        self.facts = defaults?.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: Facts].self, from: $0) } ?? facts
    }

    func remember(_ capabilities: AgentCapabilities, for agentID: String) {
        let new = Facts(capabilities)
        guard facts[agentID] != new else { return }
        facts[agentID] = new
        defaults?.set(try? JSONEncoder().encode(facts), forKey: Self.key)
    }
}
