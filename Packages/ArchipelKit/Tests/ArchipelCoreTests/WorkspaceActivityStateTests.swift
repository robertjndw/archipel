import Foundation
import Testing
@testable import ArchipelCore

struct WorkspaceActivityStateTests {
    let now = Date(timeIntervalSince1970: 1_000_000)

    func entry(_ n: Int = 0, phase: WorkspaceActivityState.Phase = .needsYou, title: String = "t", subtitle: String = "s", detail: String = "d") -> WorkspaceActivityState.Entry {
        .init(id: UUID(), phase: phase, title: title, subtitle: subtitle, detail: detail)
    }

    func make(
        _ summary: AttentionSummary,
        entries: [WorkspaceActivityState.Entry] = [],
        answerable: WorkspaceActivityState.Answerable? = nil,
        hidesText: Bool = false,
        previous: WorkspaceActivityState? = nil
    ) -> WorkspaceActivityState? {
        WorkspaceActivityState.make(summary: summary, entries: entries, answerable: answerable, hidesText: hidesText, previous: previous, now: now)
    }

    @Test func nothingToShowEndsTheActivity() {
        #expect(make(.zero, entries: [entry()]) == nil)
    }

    @Test func phaseFollowsDominantSignalAndCountsAreCopied() throws {
        let needs = try #require(make(.init(needsAttention: 2, unread: 3, working: 4)))
        #expect(needs.phase == .needsYou)
        #expect((needs.needsYou, needs.unread, needs.working) == (2, 3, 4))
        #expect(try #require(make(.init(unread: 1, working: 1))).phase == .working)
        #expect(try #require(make(.init(unread: 1))).phase == .unread)
    }

    @Test func entriesAreTheFirstFewInOrder() throws {
        let all = (0..<5).map { entry($0, title: "e\($0)") }
        let state = try #require(make(.init(needsAttention: 5), entries: all))
        #expect(state.entries.map(\.id) == all.prefix(WorkspaceActivityState.entryLimit).map(\.id))
    }

    @Test func textIsClippedWithEllipsis() throws {
        let long = String(repeating: "x", count: 500)
        let state = try #require(make(.init(needsAttention: 1), entries: [entry(title: long, subtitle: long, detail: long)]))
        let e = state.entries[0]
        #expect(e.title.count == WorkspaceActivityState.titleLimit && e.title.hasSuffix("…"))
        #expect(e.subtitle.count == WorkspaceActivityState.subtitleLimit && e.subtitle.hasSuffix("…"))
        #expect(e.detail.count == WorkspaceActivityState.detailLimit && e.detail.hasSuffix("…"))
        #expect(e.title.dropLast() == String(repeating: "x", count: WorkspaceActivityState.titleLimit - 1))
    }

    @Test func textAtTheLimitIsUntouched() throws {
        let exact = String(repeating: "y", count: WorkspaceActivityState.titleLimit)
        let state = try #require(make(.init(needsAttention: 1), entries: [entry(title: exact)]))
        #expect(state.entries[0].title == exact)
    }

    @Test func newlinesCollapseToSingleSpaces() throws {
        let state = try #require(make(.init(needsAttention: 1), entries: [entry(title: "a\nb\r\n\nc", detail: "x\ny")]))
        #expect(state.entries[0].title == "a b c")
        #expect(state.entries[0].detail == "x y")
    }

    @Test func answerableSurvivesOnlyForTheTopEntryNeedingYou() throws {
        let top = entry(), other = entry()
        let forTop = WorkspaceActivityState.Answerable(sessionID: top.id, token: "t")
        let forOther = WorkspaceActivityState.Answerable(sessionID: other.id, token: "o")
        let summary = AttentionSummary(needsAttention: 2)

        #expect(make(summary, entries: [top, other], answerable: forTop)?.answerable == forTop)
        #expect(make(summary, entries: [top, other], answerable: forOther)?.answerable == nil)
        #expect(make(summary, entries: [], answerable: forTop)?.answerable == nil)
        // Not needing the user: a stale request never gets buttons.
        #expect(make(.init(working: 1), entries: [top], answerable: forTop)?.answerable == nil)
    }

    @Test func hiddenTextKeepsOnlyCounts() throws {
        let top = entry()
        let state = try #require(make(
            .init(needsAttention: 2, unread: 1, working: 1),
            entries: [top],
            answerable: .init(sessionID: top.id, token: "t"),
            hidesText: true
        ))
        #expect(state.entries.isEmpty)
        #expect(state.answerable == nil)
        #expect(state.phase == .needsYou)
        #expect((state.needsYou, state.unread, state.working) == (2, 1, 1))
    }

    @Test func workingClockStartsOnceAndRestartsAfterAPause() throws {
        let started = try #require(make(.init(working: 1)))
        #expect(started.workingSince == now)

        let later = now.addingTimeInterval(60)
        let carried = try #require(WorkspaceActivityState.make(
            summary: .init(working: 2), entries: [], answerable: nil, hidesText: false, previous: started, now: later
        ))
        #expect(carried.workingSince == now)

        let paused = try #require(make(.init(unread: 1), previous: carried))
        #expect(paused.workingSince == nil)

        let restarted = try #require(WorkspaceActivityState.make(
            summary: .init(working: 1), entries: [], answerable: nil, hidesText: false, previous: paused, now: later
        ))
        #expect(restarted.workingSince == later)
    }

    @Test func accessibilityLabelReusesSummaryWording() throws {
        let summary = AttentionSummary(needsAttention: 1, unread: 2, working: 3)
        #expect(try #require(make(summary)).accessibilityLabel == summary.accessibilityDescription)
    }

    @Test func worstCaseStaysFarBelowTheActivityKitLimit() throws {
        let text = String(repeating: "ä😀", count: 250)
        let entries = (0..<3).map { _ in entry(title: text, subtitle: text, detail: text) }
        let state = try #require(make(
            .init(needsAttention: 999_999, unread: 999_999, working: 999_999),
            entries: entries,
            answerable: .init(sessionID: entries[0].id, token: String(repeating: "k", count: 64)),
            previous: nil
        ))
        #expect(state.answerable != nil)
        #expect(state.entries.count == 3)
        #expect(try JSONEncoder().encode(state).count < 2500)
    }

    @Test func entriesAreDroppedFromTheEndWhenCharactersAreHuge() throws {
        // One Character, 25 bytes.
        let text = String(repeating: "👨‍👩‍👧‍👦", count: 200)
        let entries = (0..<3).map { _ in entry(title: text, subtitle: text, detail: text) }
        let state = try #require(make(
            .init(needsAttention: 3),
            entries: entries,
            answerable: .init(sessionID: entries[0].id, token: "t")
        ))
        #expect(state.entries.count < 3)
        #expect(state.entries.map(\.id) == Array(entries.prefix(state.entries.count).map(\.id)))
        #expect((state.answerable == nil) == state.entries.isEmpty)
        #expect(try JSONEncoder().encode(state).count <= WorkspaceActivityState.byteBudget)
        #expect(state.needsYou == 3)
    }

    @Test func roundTripsThroughJSON() throws {
        let top = entry(title: "a", subtitle: "b", detail: "c")
        let state = try #require(make(
            .init(needsAttention: 1, unread: 2, working: 3),
            entries: [top],
            answerable: .init(sessionID: top.id, token: "t")
        ))
        let decoded = try JSONDecoder().decode(WorkspaceActivityState.self, from: JSONEncoder().encode(state))
        #expect(decoded == state)
    }
}
