import ACPKit
import Foundation

/// The models and thinking levels an agent offered when it was last asked. An agent only says
/// what it offers inside a session, so this is what lets Settings show them as choices while
/// none is open.
public struct AgentModelCatalog: Codable, Equatable, Sendable {
    /// A run of models; `name` is nil for an ungrouped list.
    public struct Group: Codable, Equatable, Sendable {
        public var name: String?
        public var choices: [ConfigOptionValue]

        public init(name: String? = nil, choices: [ConfigOptionValue]) {
            self.name = name
            self.choices = choices
        }
    }

    public var models: [Group]
    public var thoughtLevels: [ConfigOptionValue]

    public init(models: [Group] = [], thoughtLevels: [ConfigOptionValue] = []) {
        self.models = models
        self.thoughtLevels = thoughtLevels
    }

    /// What a session's controls offer, with the models under their providers as the chat's own
    /// list has them. Nil when the controls name no model, which is an agent that has not listed
    /// any yet and says nothing about what it would offer.
    public init?(controls: [ChatControl]) {
        guard let model = controls.first(where: { $0.category == .model }),
              case let .select(_, groups) = model.value
        else { return nil }
        let models = ModelSearch.providerGroups(of: groups).compactMap { group -> Group? in
            let choices = group.choices.filter(Self.isRealChoice).map { choice in
                ConfigOptionValue(value: choice.value, name: ModelSearch.title(of: choice, provider: group.name), description: choice.description)
            }
            return choices.isEmpty ? nil : Group(name: group.name, choices: choices)
        }
        guard !models.isEmpty else { return nil }
        self.models = models
        thoughtLevels = (controls.first { $0.category == .thoughtLevel }?.choices ?? []).filter(Self.isRealChoice)
    }

    /// Agents list "Default" among their choices. Whoever picks from a catalog already has a way
    /// to leave the choice to the agent, and two defaults side by side would only confuse.
    private static func isRealChoice(_ choice: ConfigOptionValue) -> Bool {
        choice.value.lowercased() != "default"
    }

    public var modelCount: Int { models.reduce(0) { $0 + $1.choices.count } }

    /// A model list cut down to the few worth showing first.
    public struct Shortlist: Equatable, Sendable {
        /// In the agent's order.
        public var shown: [ConfigOptionValue]
        /// Everything else, under its providers.
        public var others: [Group]
    }

    /// The models to show first and the ones to keep a level down, by the rule the chat's own
    /// model menu uses, with the models the user starred and chose there for `agentName`. A list
    /// short enough to show whole comes back whole.
    public func modelShortlist(current: String?, agentName: String, defaults: UserDefaults = .standard) -> Shortlist {
        let control = ChatControl(
            id: "model", name: "Model", category: .model,
            value: .select(current: current, groups: models.map { ChatControl.ChoiceGroup(name: $0.name, choices: $0.choices) })
        )
        let shortlist = control.modelShortlist(
            favorites: FavoriteModels.values(in: defaults.string(forKey: FavoriteModels.key(agentName: agentName)) ?? ""),
            recent: RecentModels.values(in: defaults.string(forKey: RecentModels.key(agentName: agentName)) ?? "")
        )
        guard let shortlist else { return Shortlist(shown: models.flatMap(\.choices), others: []) }
        return Shortlist(shown: shortlist.shown, others: shortlist.others.map { Group(name: $0.name, choices: $0.choices) })
    }

    /// The model a run would get for `wanted`, by the same rule the run uses.
    public func model(matching wanted: String) -> ConfigOptionValue? {
        let choices = models.flatMap(\.choices)
        return Self.match(wanted, among: choices).flatMap { value in choices.first { $0.value == value } }
    }

    public func thoughtLevel(matching wanted: String) -> ConfigOptionValue? {
        Self.match(wanted, among: thoughtLevels).flatMap { value in thoughtLevels.first { $0.value == value } }
    }

    /// The agent's value for what was asked for: the id itself, or a choice named that. Models
    /// are written down by people, who know "Opus" and not the agent's id for it.
    public static func match(_ wanted: String, among choices: [ConfigOptionValue]) -> String? {
        if let exact = choices.first(where: { $0.value == wanted }) { return exact.value }
        let key = wanted.lowercased()
        if let same = choices.first(where: { $0.value.lowercased() == key || $0.name.lowercased() == key }) { return same.value }
        return choices.first { $0.name.lowercased().hasPrefix(key + " ") }?.value
    }
}
