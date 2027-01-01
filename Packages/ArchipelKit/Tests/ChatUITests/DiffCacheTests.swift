@testable import ChatUI
import Foundation
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct DiffCacheTests {
    /// A cache whose analyses are counted, along with whether any ran on the main thread.
    private func countingCache(capacity: Int = 64) -> (DiffCache, Locked<(runs: Int, onMain: Bool)>) {
        let record = Locked((runs: 0, onMain: false))
        let cache = DiffCache(capacity: capacity) { key in
            record.withLock {
                $0.runs += 1
                $0.onMain = $0.onMain || Thread.isMainThread
            }
            return LineDiff.analysis(old: key.oldText?.load(), new: key.newText.load() ?? "")
        }
        return (cache, record)
    }

    @Test func equalTextsAreAnalysedOnceOffTheMainThread() async throws {
        let (cache, record) = countingCache()
        // Built separately, so the strings are equal without sharing storage.
        let first = cache.entry(for: .init(oldText: "a\nb\n", newText: String("a\nB\n")))
        let second = cache.entry(for: .init(oldText: String("a\nb\n"), newText: "a\nB\n"))
        #expect(first === second)
        try await waitUntil("the analysis is ready") { first.analysis != nil }
        #expect(first.analysis?.stats == LineDiff.Stats(added: 1, removed: 1))
        #expect(first.analysis?.lines.map(\.kind) == [.context, .removed, .added])
        _ = cache.entry(for: .init(oldText: "a\nb\n", newText: "a\nB\n"))
        #expect(cache.analysesStarted == 1)
        #expect(record.withLock { $0.runs } == 1)
        #expect(!record.withLock { $0.onMain })
    }

    @Test func theLeastRecentlyUsedEntryGoesFirst() async throws {
        let (cache, _) = countingCache(capacity: 2)
        let entries = ["1", "2"].map { cache.entry(for: .init(oldText: nil, newText: .whole($0))) }
        // Unfinished entries are never dropped.
        try await waitUntil("both are ready") { entries.allSatisfy { $0.analysis != nil } }
        _ = cache.entry(for: .init(oldText: nil, newText: "1"))
        _ = cache.entry(for: .init(oldText: nil, newText: "3"))
        #expect(cache.count == 2)
        #expect(cache.analysesStarted == 3)
        // "1" was used after "2", so "2" was dropped and has to be worked out again.
        _ = cache.entry(for: .init(oldText: nil, newText: "1"))
        #expect(cache.analysesStarted == 3)
        _ = cache.entry(for: .init(oldText: nil, newText: "2"))
        #expect(cache.analysesStarted == 4)
    }

    @Test func editsOfOneCallDoNotPushEachOtherOut() async throws {
        let (cache, record) = countingCache(capacity: 4)
        let keys = (0..<10).map { DiffCache.Key(oldText: "old \($0)\n", newText: "new \($0)\n") }
        let entries = keys.map { cache.entry(for: $0) }
        // Asked again before any is ready, as a redrawn row does.
        #expect(zip(keys, entries).allSatisfy { cache.entry(for: $0) === $1 })
        try await waitUntil("all are ready") { entries.allSatisfy { $0.analysis != nil } }
        #expect(cache.analysesStarted == 10)
        #expect(record.withLock { $0.runs } == 10)
        // They are finished, so the next entry shrinks the cache again.
        _ = cache.entry(for: .init(oldText: nil, newText: "later"))
        #expect(cache.count == 4)
    }

    @Test func aCallsTotalIsWorkedOutOnce() async throws {
        let (cache, record) = countingCache(capacity: 4)
        let keys = (0..<10).map { DiffCache.Key(oldText: "old \($0)\n", newText: "new \($0)\nmore\n") }
        let total = cache.total(of: keys)
        #expect(cache.total(of: keys) === total)
        try await waitUntil("the total is ready") { total.value != nil }
        #expect(total.value == DiffTotal(stats: LineDiff.Stats(added: 20, removed: 10)))
        #expect(cache.total(of: keys).value != nil)
        #expect(record.withLock { $0.runs } == 10)
        #expect(cache.count == 0)
        // It is still found after one of the call's texts went to disk.
        cache.rename(keys[3], to: .init(oldText: nil, newText: "elsewhere"))
        var renamed = keys
        renamed[3] = .init(oldText: nil, newText: "elsewhere")
        #expect(cache.total(of: renamed) === total)
    }

    @Test func theFewestLinesAreChanged() {
        var state: UInt64 = 7
        func random(upTo limit: UInt64) -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (state >> 33) % (limit + 1)
        }
        for _ in 0..<300 {
            let old = (0..<random(upTo: 14)).map { _ in "\(random(upTo: 4))" }
            let new = (0..<random(upTo: 14)).map { _ in "\(random(upTo: 4))" }
            let (changes, isApproximate) = LineDiff.changesAndPrecision(old: old.map { $0 + "\n" }.joined(), new: new.map { $0 + "\n" }.joined())
            #expect(!isApproximate)
            #expect(changes.filter { $0.kind != .added }.map { String($0.text) } == old)
            #expect(changes.filter { $0.kind != .removed }.map { String($0.text) } == new)
            #expect(changes.count { $0.kind != .context } == new.difference(from: old).count)
        }
    }

    @Test func aRewrittenFileIsNotSearchedToTheEnd() {
        let half = LineDiff.maximumChanges / 2
        func file(_ name: String, lines: Int) -> String {
            (["start"] + (0..<lines).map { "\(name) \($0)" } + ["end"]).joined(separator: "\n")
        }
        #expect(LineDiff.analysis(old: file("old", lines: half), new: file("new", lines: half)).stats == LineDiff.Stats(added: half, removed: half))
        let rewritten = LineDiff.analysis(old: file("old", lines: half + 1), new: file("new", lines: half + 1))
        #expect(rewritten.isApproximate)
        // Equal lines at both ends still count as unchanged.
        #expect(rewritten.stats == LineDiff.Stats(added: half + 1, removed: half + 1))
        #expect(rewritten.lines.first?.kind == .context)
    }

    @Test func textsTooLongToCompareAreMarkedApproximate() {
        let old = (0...LineDiff.maximumLines).map { "old \($0)" }.joined(separator: "\n")
        let analysis = LineDiff.analysis(old: old, new: "new\n")
        #expect(analysis.isApproximate)
        #expect(analysis.stats == LineDiff.Stats(added: 1, removed: LineDiff.maximumLines + 1))
        #expect(analysis.lines.count == LineDiff.maximumShownLines)
        #expect(analysis.hiddenLineCount == LineDiff.maximumLines + 2 - LineDiff.maximumShownLines)
        #expect(!LineDiff.analysis(old: "a\n", new: "b\n").isApproximate)
    }
}
