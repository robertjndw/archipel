import ACPKit
@testable import ChatUI
import Foundation
import Testing

@Suite
struct AgentModelCatalogTests {
    private func select(_ id: String, _ category: ConfigOptionCategory, _ choices: [(String, String)]) -> ChatControl {
        ChatControl(id: id, name: id, category: category, value: .select(
            current: choices.first?.0,
            groups: [ChatControl.ChoiceGroup(name: nil, choices: choices.map { ConfigOptionValue(value: $0.0, name: $0.1) })]
        ))
    }

    private var claude: [ChatControl] {
        [
            select("mode", .mode, [("default", "Manual"), ("plan", "Plan")]),
            select("model", .model, [("default", "Default (recommended)"), ("opus", "Opus 5.5"), ("fable", "Fable 5.2"), ("sonnet", "Sonnet 5.5")]),
            select("effort", .thoughtLevel, [("default", "Default"), ("low", "Low"), ("medium", "Medium"), ("high", "High")]),
        ]
    }

    @Test func takesModelsAndThinkingLevelsWithoutTheAgentsOwnDefaults() throws {
        let catalog = try #require(AgentModelCatalog(controls: claude))
        #expect(catalog.models.count == 1)
        #expect(catalog.models[0].name == nil)
        #expect(catalog.models[0].choices.map(\.value) == ["opus", "fable", "sonnet"])
        #expect(catalog.thoughtLevels.map(\.value) == ["low", "medium", "high"])
    }

    @Test func controlsWithoutModelsMakeNoCatalog() {
        #expect(AgentModelCatalog(controls: []) == nil)
        #expect(AgentModelCatalog(controls: [select("mode", .mode, [("plan", "Plan")])]) == nil)
        #expect(AgentModelCatalog(controls: [select("model", .model, [("default", "Default")])]) == nil)
    }

    @Test func flatProviderListsAreGroupedAndNamedWithoutTheirProvider() throws {
        let controls = [select("model", .model, [
            ("anthropic/claude-fable-5", "anthropic/Claude Fable 5"),
            ("openai/gpt-6", "openai/GPT 6"),
            ("anthropic/claude-opus-5", "anthropic/Claude Opus 5"),
        ])]
        let catalog = try #require(AgentModelCatalog(controls: controls))
        #expect(catalog.models.map(\.name) == ["anthropic", "openai"])
        #expect(catalog.models[0].choices.map(\.name) == ["Claude Fable 5", "Claude Opus 5"])
        #expect(catalog.modelCount == 3)
        // The id is what a run is given, so it stays whole.
        #expect(catalog.model(matching: "openai/gpt-6")?.name == "GPT 6")
    }

    @Test func findsWhatAHandWrittenNameMeans() throws {
        let catalog = try #require(AgentModelCatalog(controls: claude))
        #expect(catalog.model(matching: "opus")?.name == "Opus 5.5")
        #expect(catalog.model(matching: "Fable")?.value == "fable")
        #expect(catalog.model(matching: "Sonnet 5.5")?.value == "sonnet")
        #expect(catalog.model(matching: "haiku") == nil)
        #expect(catalog.thoughtLevel(matching: "HIGH")?.value == "high")
        #expect(catalog.thoughtLevel(matching: "xhigh") == nil)
    }

    @Test func aLongListShowsAFewModelsAndKeepsTheRestBehind() throws {
        let defaults = try #require(UserDefaults(suiteName: "AgentModelCatalogTests"))
        defaults.removePersistentDomain(forName: "AgentModelCatalogTests")
        let models = (1...12).map { ConfigOptionValue(value: "m\($0)", name: "Model \($0)") }
        let catalog = AgentModelCatalog(models: [.init(choices: models)])

        let plain = catalog.modelShortlist(current: nil, agentName: "Agent", defaults: defaults)
        #expect(plain.shown.map(\.value) == ["m1", "m2", "m3", "m4", "m5"])
        #expect(plain.others.flatMap(\.choices).count == 7)

        // The model in use and the ones chosen in a chat come first, shown in the agent's order.
        defaults.set("m11", forKey: RecentModels.key(agentName: "Agent"))
        let used = catalog.modelShortlist(current: "m9", agentName: "Agent", defaults: defaults)
        #expect(used.shown.map(\.value) == ["m1", "m2", "m3", "m9", "m11"])
        #expect(!used.others.flatMap(\.choices).contains { $0.value == "m9" })
    }

    @Test func aShortListStaysWhole() throws {
        let catalog = try #require(AgentModelCatalog(controls: claude))
        let shortlist = catalog.modelShortlist(current: "opus", agentName: "Agent")
        #expect(shortlist.shown.map(\.value) == ["opus", "fable", "sonnet"])
        #expect(shortlist.others.isEmpty)
    }

    @Test func survivesBeingStored() throws {
        let catalog = try #require(AgentModelCatalog(controls: claude))
        let data = try JSONEncoder().encode(["claude": catalog])
        #expect(try JSONDecoder().decode([String: AgentModelCatalog].self, from: data) == ["claude": catalog])
    }
}
