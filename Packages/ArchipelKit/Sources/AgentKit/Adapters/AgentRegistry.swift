import ArchipelCore

/// The agents the app offers, in menu order. A value rather than a global list, so agents the user
/// defines could be added later without touching the call sites.
public struct AgentRegistry: Sendable {
    public let adapters: [any AgentAdapter]

    public init(adapters: [any AgentAdapter]) {
        self.adapters = adapters
    }

    public static let builtIn = AgentRegistry(adapters: [ClaudeAdapter(), CodexAdapter(), OpenCodeAdapter(), ShellAdapter()])

    public func adapter(id: String) -> (any AgentAdapter)? {
        adapters.first { $0.id == id }
    }

    /// The adapter that decodes envelopes with this `source`. Nil for a source nobody claims, such
    /// as one sent by a newer helper.
    public func adapter(forHookSource source: String) -> (any AgentAdapter)? {
        adapters.first { $0.hookSources.contains(source) }
    }

    /// The agent that runs under this process label (see `ProcessLabel`), for one the user started
    /// by hand. Nil for a shell or any other program.
    public func adapter(forProcessLabel label: String) -> (any AgentAdapter)? {
        adapters.first { $0.processLabels.contains(label) }
    }

    /// The agent whose subscription these limits belong to.
    public func adapter(forUsage provider: UsageProvider) -> (any AgentAdapter)? {
        adapters.first { $0.capabilities.usage?.provider == provider }
    }

    /// The agents that report subscription limits, one per provider, in menu order.
    public var usageReporters: [any AgentAdapter] {
        var seen: Set<UsageProvider> = []
        return adapters.filter { adapter in
            guard let provider = adapter.capabilities.usage?.provider else { return false }
            return seen.insert(provider).inserted
        }
    }

    /// `readings` in the order the status bar shows them: those of `usageReporters` in its order,
    /// then any no agent claims, by provider. Those are kept from an agent the app no longer offers,
    /// and still say something until their windows reset.
    public func ordered(_ readings: [UsageProvider: ProviderUsage]) -> [ProviderUsage] {
        let known = usageReporters.compactMap { $0.capabilities.usage?.provider }
        let unclaimed = readings.keys.filter { !known.contains($0) }.sorted { $0.rawValue < $1.rawValue }
        return (known + unclaimed).compactMap { readings[$0] }
    }
}

extension RunEffortProfile {
    /// The tiers each agent in the registry declares, which Settings lets the user edit.
    public static let builtIn = RunEffortProfile(registry: .builtIn)

    public init(registry: AgentRegistry) {
        self.init(tiers: Dictionary(uniqueKeysWithValues: registry.adapters.compactMap { adapter in
            adapter.effortTiers.isEmpty ? nil : (adapter.id, adapter.effortTiers)
        }))
    }
}
