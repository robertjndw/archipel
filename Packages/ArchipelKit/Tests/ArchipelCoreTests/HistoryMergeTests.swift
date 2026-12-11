import Foundation
import Testing
@testable import ArchipelCore

struct HistoryMergeTests {
    private struct Item: Equatable {
        var id: String
        var date: Date?
    }

    private func at(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSinceReferenceDate: seconds)
    }

    private func merge(_ lists: [[Item]]) -> [String] {
        HistoryMerge.merge(lists, date: \.date).map(\.id)
    }

    @Test func interleavesListsNewestFirst() {
        let claude = [Item(id: "c1", date: at(300)), Item(id: "c2", date: at(100))]
        let codex = [Item(id: "x1", date: at(200)), Item(id: "x2", date: at(50))]
        #expect(merge([claude, codex]) == ["c1", "x1", "c2", "x2"])
    }

    @Test func undatedGoLastInTheOrderTheyCameIn() {
        let claude = [Item(id: "c1", date: nil), Item(id: "c2", date: at(100))]
        let codex = [Item(id: "x1", date: nil), Item(id: "x2", date: at(200))]
        #expect(merge([claude, codex]) == ["x2", "c2", "c1", "x1"])
    }

    @Test func equalTimesKeepListThenListOrder() {
        let claude = [Item(id: "c1", date: at(100)), Item(id: "c2", date: at(100))]
        let codex = [Item(id: "x1", date: at(100))]
        #expect(merge([claude, codex]) == ["c1", "c2", "x1"])
        #expect(merge([codex, claude]) == ["x1", "c1", "c2"])
    }

    @Test func emptyListsMergeToNothing() {
        #expect(merge([]) == [])
        #expect(merge([[], []]) == [])
    }
}
