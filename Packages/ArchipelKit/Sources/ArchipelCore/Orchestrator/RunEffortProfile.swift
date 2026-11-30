import Foundation

/// Which model and thinking level each role gets at each effort level.
///
/// Model and thinking-level ids belong to each agent and differ between them, so the mapping is data
/// with built-in defaults the user can edit in Settings.
public struct RunEffortProfile: Codable, Equatable, Sendable {
    public struct Tier: Codable, Equatable, Sendable {
        /// The agent's id for the model, or nil for the agent's own default.
        public var model: String?
        /// The agent's id for its thinking level (such as "low", "medium", "high"), or nil for its default.
        public var thoughtLevel: String?

        public init(model: String? = nil, thoughtLevel: String? = nil) {
            self.model = model
            self.thoughtLevel = thoughtLevel
        }
    }

    /// Per agent (keyed by `AgentKind` raw value), the tier for each effort level.
    public var tiers: [String: [RunEffort: Tier]]

    public init(tiers: [String: [RunEffort: Tier]] = [:]) {
        self.tiers = tiers
    }

    public static let builtIn = RunEffortProfile(tiers: [
        AgentKind.claude.rawValue: [
            .economy: Tier(model: "sonnet", thoughtLevel: "low"),
            .balanced: Tier(model: "opus", thoughtLevel: "medium"),
            .thorough: Tier(model: "fable", thoughtLevel: "high"),
        ],
        // Codex model ids change often and have no cheap-to-strong order to rely on, so only the
        // thinking level scales.
        AgentKind.codex.rawValue: [
            .economy: Tier(thoughtLevel: "low"),
            .balanced: Tier(thoughtLevel: "medium"),
            .thorough: Tier(thoughtLevel: "high"),
        ],
        AgentKind.opencode.rawValue: [
            .economy: Tier(thoughtLevel: "low"),
            .balanced: Tier(thoughtLevel: "medium"),
            .thorough: Tier(thoughtLevel: "high"),
        ],
    ])

    /// What a role should run on. An explicit choice in `assignment` wins field by field; otherwise the tier for
    /// the role's effective effort. Planner and reviewer run one level above the run's effort (capped at
    /// thorough) because planning and review are where judgment pays off and they are a small share of
    /// the tokens; workers are the bulk of the spend and run at the run's effort. An agent without an entry
    /// gets nil for both, which means its own defaults.
    public func tier(for role: RunRole, assignment: RoleAssignment?, agent: AgentKind, effort: RunEffort) -> Tier {
        let effective = Self.effectiveEffort(for: role, effort: effort)
        let base = tiers[agent.rawValue]?[effective]
        return Tier(
            model: assignment?.model ?? base?.model,
            thoughtLevel: assignment?.thoughtLevel ?? base?.thoughtLevel
        )
    }

    static func effectiveEffort(for role: RunRole, effort: RunEffort) -> RunEffort {
        guard role != .worker else { return effort }
        switch effort {
        case .economy: return .balanced
        case .balanced, .thorough: return .thorough
        }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Keyed by the raw effort name because Codable writes a dictionary with a non-String key as a
        // flat array. An effort name this build does not know is skipped: decoding it as the fallback
        // would overwrite the real balanced tier.
        let raw = try c.decodeIfPresent([String: [String: Tier]].self, forKey: .tiers) ?? [:]
        tiers = raw.mapValues { byEffort in
            Dictionary(uniqueKeysWithValues: byEffort.compactMap { key, value in
                RunEffort(rawValue: key).map { ($0, value) }
            })
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let raw = tiers.mapValues { byEffort in
            Dictionary(uniqueKeysWithValues: byEffort.map { ($0.key.rawValue, $0.value) })
        }
        try c.encode(raw, forKey: .tiers)
    }

    private enum CodingKeys: String, CodingKey { case tiers }
}
