import Foundation
import Testing
@testable import ArchipelCore

struct OrchestratorEffortProfileTests {
    /// The tiers of today's built-in agents, spelled out here because ArchipelCore does not know any.
    let profile = RunEffortProfile(tiers: [
        "claude": [
            .economy: .init(model: "sonnet", thoughtLevel: "low"),
            .balanced: .init(model: "opus", thoughtLevel: "medium"),
            .thorough: .init(model: "fable", thoughtLevel: "high"),
        ],
        "codex": [
            .economy: .init(thoughtLevel: "low"),
            .balanced: .init(thoughtLevel: "medium"),
            .thorough: .init(thoughtLevel: "high"),
        ],
    ])

    func tier(_ role: RunRole, _ effort: RunEffort, agent: AgentKind = .claude, assignment: RoleAssignment? = nil) -> RunEffortProfile.Tier {
        profile.tier(for: role, assignment: assignment, agent: agent, effort: effort)
    }

    @Test func workersRunAtTheRunsEffort() {
        #expect(tier(.worker, .economy).model == "sonnet")
        #expect(tier(.worker, .balanced).model == "opus")
        #expect(tier(.worker, .thorough).model == "fable")
    }

    @Test func plannerAndReviewerRunOneLevelAboveCappedAtThorough() {
        for role in [RunRole.planner, .reviewer] {
            #expect(tier(role, .economy) == .init(model: "opus", thoughtLevel: "medium"))
            #expect(tier(role, .balanced) == .init(model: "fable", thoughtLevel: "high"))
            #expect(tier(role, .thorough) == .init(model: "fable", thoughtLevel: "high"))
        }
    }

    @Test func explicitAssignmentWinsFieldByField() {
        let modelOnly = RoleAssignment(agent: .claude, model: "haiku")
        #expect(tier(.worker, .balanced, assignment: modelOnly) == .init(model: "haiku", thoughtLevel: "medium"))
        let levelOnly = RoleAssignment(agent: .claude, thoughtLevel: "max")
        #expect(tier(.worker, .balanced, assignment: levelOnly) == .init(model: "opus", thoughtLevel: "max"))
        let both = RoleAssignment(agent: .claude, model: "haiku", thoughtLevel: "max")
        #expect(tier(.planner, .economy, assignment: both) == .init(model: "haiku", thoughtLevel: "max"))
        let neither = RoleAssignment(agent: .claude)
        #expect(tier(.worker, .economy, assignment: neither) == .init(model: "sonnet", thoughtLevel: "low"))
    }

    @Test func unknownAgentGetsItsDefaults() {
        #expect(tier(.worker, .thorough, agent: AgentKind(rawValue: "mystery")) == .init())
        #expect(tier(.worker, .thorough, agent: .shell) == .init())
        let assigned = RoleAssignment(agent: .shell, model: "m")
        #expect(tier(.worker, .thorough, agent: .shell, assignment: assigned) == .init(model: "m", thoughtLevel: nil))
    }

    @Test func codexKeepsItsOwnModel() {
        #expect(tier(.worker, .thorough, agent: .codex) == .init(model: nil, thoughtLevel: "high"))
        #expect(tier(.planner, .economy, agent: .codex) == .init(model: nil, thoughtLevel: "medium"))
    }

    @Test func jsonShapeIsAgentThenEffortName() throws {
        let custom = RunEffortProfile(tiers: ["claude": [.economy: .init(model: "m", thoughtLevel: "l")]])
        let data = try JSONEncoder().encode(custom)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tiers = try #require(object["tiers"] as? [String: [String: [String: String]]])
        #expect(tiers == ["claude": ["economy": ["model": "m", "thoughtLevel": "l"]]])
        #expect(try JSONDecoder().decode(RunEffortProfile.self, from: data) == custom)
    }

    @Test func profileRoundTrips() throws {
        let data = try JSONEncoder().encode(profile)
        #expect(try JSONDecoder().decode(RunEffortProfile.self, from: data) == profile)
    }

    @Test func unknownEffortNameIsSkipped() throws {
        let json = #"{"tiers":{"claude":{"balanced":{"model":"opus"},"extreme":{"model":"x"}}}}"#
        let decoded = try JSONDecoder().decode(RunEffortProfile.self, from: Data(json.utf8))
        #expect(decoded.tiers["claude"] == [.balanced: .init(model: "opus", thoughtLevel: nil)])
    }

    @Test func missingTiersDecodeEmpty() throws {
        let decoded = try JSONDecoder().decode(RunEffortProfile.self, from: Data("{}".utf8))
        #expect(decoded.tiers.isEmpty)
    }
}
