import ArchipelCore
import Foundation
import Testing

private let now = Date(timeIntervalSince1970: 1_800_000_000)

struct UsagePaceTests {
    // A 5-hour window that started two hours before `now`.
    private let window = { (percent: Double) in
        UsageWindow(usedPercent: percent, windowMinutes: 300, resetsAt: now.addingTimeInterval(3 * 3600))
    }

    @Test func elapsedFraction() {
        #expect(window(10).elapsedFraction(at: now) == 0.4)
        #expect(UsageWindow(usedPercent: 10, windowMinutes: 300, resetsAt: nil).elapsedFraction(at: now) == nil)
    }

    @Test func runsOutBeforeTheReset() throws {
        // 80% in two hours is 40% an hour, so the last 20% go in half an hour.
        let exhaustion = try #require(window(80).projectedExhaustion(at: now))
        #expect(abs(exhaustion.timeIntervalSince(now) - 1800) < 1)
    }

    @Test func lastsUntilTheReset() {
        // 20% in two hours leaves plenty for the remaining three.
        #expect(window(20).projectedExhaustion(at: now) == nil)
        #expect(window(0).projectedExhaustion(at: now) == nil)
    }

    @Test func tooEarlyToTell() {
        let fresh = UsageWindow(usedPercent: 30, windowMinutes: 300, resetsAt: now.addingTimeInterval(299 * 60))
        #expect(fresh.projectedExhaustion(at: now) == nil)
    }
}

struct ProviderUsageArchiveTests {
    /// What earlier versions saved under `usage.lastReadings`, when the provider was a closed enum.
    private let archived = #"[{"provider":"claude","windows":[{"usedPercent":42,"windowMinutes":300,"resetsAt":800003600}],"updatedAt":800000000},{"provider":"codex","windows":[],"updatedAt":800000000}]"#

    @Test func readsReadingsSavedBefore() throws {
        let readings = try JSONDecoder().decode([ProviderUsage].self, from: Data(archived.utf8))
        #expect(readings.map(\.provider) == [UsageProvider(rawValue: "claude"), UsageProvider(rawValue: "codex")])
        #expect(readings.first?.windows == [UsageWindow(usedPercent: 42, windowMinutes: 300, resetsAt: Date(timeIntervalSinceReferenceDate: 800_003_600))])
        #expect(readings.first?.updatedAt == Date(timeIntervalSinceReferenceDate: 800_000_000))
    }

    /// An older version reading what this one saved still finds a bare string where it expects its enum.
    @Test func writesTheProviderAsABareString() throws {
        let reading = ProviderUsage(provider: UsageProvider(rawValue: "codex"), windows: [], updatedAt: Date(timeIntervalSinceReferenceDate: 0))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = String(decoding: try encoder.encode(reading), as: UTF8.self)
        #expect(json == #"{"provider":"codex","updatedAt":0,"windows":[]}"#)
    }

    @Test func keepsAProviderNoAgentKnows() throws {
        let json = #"{"provider":"gemini","windows":[],"updatedAt":0}"#
        #expect(try JSONDecoder().decode(ProviderUsage.self, from: Data(json.utf8)).provider.rawValue == "gemini")
    }
}

struct UsageSignOutTests {
    private func reading(_ provider: String, at seconds: TimeInterval) -> ProviderUsage {
        ProviderUsage(provider: UsageProvider(rawValue: provider), windows: [], updatedAt: Date(timeIntervalSince1970: seconds))
    }

    @Test func onlyReadingsFromAfterTheSignOutCount() throws {
        var signOuts = UsageSignOuts()
        #expect(signOuts.accepts(reading("codex", at: 100)))
        signOuts.signedOut(of: UsageProvider(rawValue: "codex"), at: Date(timeIntervalSince1970: 200))
        let restored = try JSONDecoder().decode(UsageSignOuts.self, from: JSONEncoder().encode(signOuts))
        #expect(restored == signOuts)
        #expect(!restored.accepts(reading("codex", at: 200)))
        #expect(restored.accepts(reading("codex", at: 201)))
        #expect(restored.accepts(reading("claude", at: 100)))
    }
}
