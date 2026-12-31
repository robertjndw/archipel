import ACPKit
import Foundation
import Observation

/// An edit's diff as the transcript shows it: the counts and the first lines.
struct DiffAnalysis: Equatable, Sendable {
    var stats: LineDiff.Stats
    /// The unified diff, up to `LineDiff.maximumShownLines` lines.
    var lines: [DiffLine]
    /// Lines of the diff past those in `lines`.
    var hiddenLineCount: Int
    /// The texts were too long to compare, so every old line counts as removed and every new one
    /// as added. The counts say little then.
    var isApproximate: Bool
}

/// The added and removed lines of several edits together.
struct DiffTotal: Equatable, Sendable {
    var stats = LineDiff.Stats(added: 0, removed: 0)
    /// True if any of the edits is approximate, see `DiffAnalysis`.
    var isApproximate = false

    mutating func add(_ other: DiffTotal) {
        stats.added += other.stats.added
        stats.removed += other.stats.removed
        isApproximate = isApproximate || other.isApproximate
    }
}

extension DiffTotal {
    init(_ analysis: DiffAnalysis) {
        self.init(stats: analysis.stats, isApproximate: analysis.isApproximate)
    }
}

/// Diffs worked out once per distinct edit, off the main actor.
///
/// Agents send whole files as the old and new text of an edit, and comparing two large files takes
/// long enough to stall the transcript. A view's body runs again on every hover and every streamed
/// update, so rows ask here instead: the first request starts the work in the background, and
/// every later one for the same texts, from any row or card of the chat, shares its result.
@MainActor
final class DiffCache {
    /// The texts themselves: an edit sent twice, as a permission card and then as a tool call,
    /// is one entry. Equal strings usually share storage, so comparing them is cheap.
    struct Key: Hashable, Sendable {
        var oldText: HeldText?
        var newText: HeldText

        /// Texts in memory are hashed by size only. They can be whole files, and rows look them up on every
        /// hover.
        func hash(into hasher: inout Hasher) {
            for text in [oldText, newText] {
                switch text {
                case let .whole(text): hasher.combine(text.utf8.count)
                case let .stored(text): hasher.combine(text)
                case nil: hasher.combine(0)
                }
            }
        }
    }

    /// One edit's analysis, nil until it is ready. Observed on its own, so a finished diff only
    /// redraws the views that show it.
    @MainActor @Observable
    final class Entry {
        fileprivate(set) var analysis: DiffAnalysis?
        @ObservationIgnored fileprivate var lastUse = 0
    }

    /// The counts of all edits of one call, nil until all are compared.
    @MainActor @Observable
    final class Total {
        fileprivate(set) var value: DiffTotal?
        @ObservationIgnored fileprivate var lastUse = 0
    }

    /// Comparing two large files briefly takes a full core and a lot of memory, and an agent can edit any
    /// number of files at once.
    private static let maximumRunning = 2

    /// Bounded by count rather than by what is left in the transcript: a lazy transcript only
    /// asks for rows on screen, so the least recently asked for are the ones nobody is looking at.
    /// Unfinished entries are never dropped: a single call can have more edits than this, and they would
    /// push each other out before any was shown.
    let capacity: Int
    private let analyze: @Sendable (Key) -> DiffAnalysis
    private var entries: [Key: Entry] = [:]
    private var totals: [[Key]: Total] = [:]
    private var waiting: [@MainActor () async -> Void] = []
    private var running = 0
    private var uses = 0
    /// How many analyses were started, for tests.
    private(set) var analysesStarted = 0

    init(capacity: Int = 64, analyze: @escaping @Sendable (Key) -> DiffAnalysis = { LineDiff.analysis(old: $0.oldText?.load(), new: $0.newText.load() ?? "") }) {
        self.capacity = capacity
        self.analyze = analyze
    }

    /// The entry for `key`, starting its analysis when it is new. Safe to call from a body: what
    /// it changes is not observed.
    func entry(for key: Key) -> Entry {
        uses += 1
        if let entry = entries[key] {
            entry.lastUse = uses
            return entry
        }
        let entry = Entry()
        entry.lastUse = uses
        entries[key] = entry
        analysesStarted += 1
        run { [analyze] in
            entry.analysis = await Task.detached(priority: .userInitiated) { analyze(key) }.value
        }
        while entries.count > capacity,
              let oldest = entries.filter({ $0.value.analysis != nil }).min(by: { $0.value.lastUse < $1.value.lastUse })?.key
        {
            entries[oldest] = nil
        }
        return entry
    }

    /// The counts of a call's edits together. Cached separately, since the row shows nothing else and a
    /// patch with hundreds of edits would fill the cache with entries.
    func total(of keys: [Key]) -> Total {
        uses += 1
        if let total = totals[keys] {
            total.lastUse = uses
            return total
        }
        let total = Total()
        total.lastUse = uses
        totals[keys] = total
        run { [analyze, weak self] in
            let known = keys.map { self?.entries[$0]?.analysis.map(DiffTotal.init) }
            total.value = await Task.detached(priority: .userInitiated) {
                zip(keys, known).reduce(into: DiffTotal()) { $0.add($1.1 ?? DiffTotal(analyze($1.0))) }
            }.value
        }
        while totals.count > capacity, let oldest = totals.filter({ $0.value.value != nil }).min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
            totals[oldest] = nil
        }
        return total
    }

    private func run(_ work: @escaping @MainActor () async -> Void) {
        waiting.append(work)
        startWaiting()
    }

    private func startWaiting() {
        while running < Self.maximumRunning, !waiting.isEmpty {
            running += 1
            let work = waiting.removeFirst()
            // Weak, so waiting work is dropped when the chat goes away.
            Task { [weak self] in
                await work()
                self?.running -= 1
                self?.startWaiting()
            }
        }
    }

    /// Lets go of an edit's texts once they are on disk. A view that shows it goes on with the
    /// analysis it has.
    func rename(_ old: Key, to new: Key) {
        if let entry = entries.removeValue(forKey: old) { entries[new] = entry }
        for keys in totals.keys where keys.contains(old) {
            totals[keys.map { $0 == old ? new : $0 }] = totals.removeValue(forKey: keys)
        }
    }

    var count: Int { entries.count }

    /// For views that are shown without a chat, such as a lone diff in a preview.
    static let fallback = DiffCache()
}

extension DiffCache.Key {
    init(oldText: String?, newText: String) {
        self.init(oldText: oldText.map(HeldText.whole), newText: .whole(newText))
    }
}

extension LineDiff {
    static func analysis(of diff: ToolCallDiff) -> DiffAnalysis {
        analysis(old: diff.oldText?.load(), new: diff.newText.load() ?? "")
    }

    /// Lines past this are summed up in one line. A view per line is fine for an edit, not for a
    /// whole generated file.
    static let maximumShownLines = 600

    /// Everything the transcript shows of one edit, from one pass over the texts.
    static func analysis(old: String?, new: String, context: Int = 3) -> DiffAnalysis {
        let (changes, isApproximate) = changesAndPrecision(old: old, new: new)
        var stats = Stats(added: 0, removed: 0)
        for change in changes {
            switch change.kind {
            case .added: stats.added += 1
            case .removed: stats.removed += 1
            case .context, .gap: break
            }
        }
        let all = trimmed(changes, context: context)
        return DiffAnalysis(
            stats: stats,
            lines: Array(all.prefix(maximumShownLines)),
            hiddenLineCount: max(0, all.count - maximumShownLines),
            isApproximate: isApproximate
        )
    }
}
