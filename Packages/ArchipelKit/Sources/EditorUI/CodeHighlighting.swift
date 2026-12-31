import SwiftUI

/// Colors one code block, repeatedly while it streams in.
///
/// Passes run at a steady interval. A fast agent never pauses, so waiting for a pause would color all of
/// the code at once at the end.
@MainActor @Observable
final class CodeHighlighting {
    /// What is colored so far. It lags behind the code while the block grows.
    private(set) var highlighted: HighlightedCode?
    /// What the body found in the cache. Not observed, since the body already has the colors then.
    @ObservationIgnored private var known: (key: HighlightCache.Key, colors: HighlightedCode)?
    @ObservationIgnored private var done: HighlightCache.Key?
    @ObservationIgnored private var wanted: HighlightCache.Key?
    @ObservationIgnored private var isGrowing = false
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var pause: Task<Void, Never>?
    @ObservationIgnored private let cache: HighlightCache
    @ObservationIgnored private let findRuns: SyntaxHighlighter.FindRuns

    /// The least time between two passes over a growing block.
    private static let interval: Duration = .milliseconds(300)

    init(cache: HighlightCache = .shared, findRuns: @escaping SyntaxHighlighter.FindRuns = SyntaxHighlighter.findRuns) {
        self.cache = cache
        self.findRuns = findRuns
    }

    /// For the body. A block seen before gets its colors in the first frame and is laid out only once.
    func colors(for key: HighlightCache.Key, isGrowing: Bool) -> HighlightedCode? {
        if isGrowing || highlighted?.code == key.code { return highlighted }
        if known?.key != key { known = cache[key].map { (key, $0) } }
        return known?.colors ?? highlighted
    }

    func show(_ key: HighlightCache.Key, isGrowing: Bool) {
        wanted = key
        self.isGrowing = isGrowing
        // All of the code is here, so there is no need to sit out the interval.
        if !isGrowing { pause?.cancel() }
        guard key.language != nil, !key.code.isEmpty else { return stop() }
        if done == key { return keep() }
        if !isGrowing, let colors = cache[key] {
            done = key
            if known?.key != key { highlighted = colors }
            return
        }
        if work == nil {
            work = Task { await highlight() }
        }
    }

    /// For a block that goes off screen. It also gives up its place in the shared highlighter's queue.
    func stop() {
        work?.cancel()
        work = nil
        pause?.cancel()
    }

    /// Caches finished blocks only. Every pass over a growing one would take up an entry.
    private func keep() {
        guard !isGrowing, let key = done, key == wanted, let highlighted, highlighted.code == key.code else { return }
        cache[key] = HighlightedCode(code: highlighted.code, text: highlighted.text)
    }

    private func highlight() async {
        while let key = wanted, key != done, let language = key.language {
            let start = ContinuousClock.now
            let runs = await findRuns(key.code, language)
            guard !Task.isCancelled else { return }
            if let runs {
                let result = await Self.colored(key.code, runs: runs, palette: SyntaxPalette.colors, inParts: isGrowing)
                guard !Task.isCancelled else { return }
                highlighted = result
            }
            done = key
            keep()
            guard isGrowing else { continue }
            // Wait even when nothing new has arrived, or the next piece would start a pass right away.
            // A long block takes longer each time, so it also waits longer and doesn't keep a core busy.
            let rest = max(Self.interval, start.duration(to: .now) * 4)
            let pause = Task { _ = try? await Task.sleep(for: rest) }
            self.pause = pause
            await pause.value
            guard !Task.isCancelled else { return }
        }
        work = nil
    }

    @concurrent
    private nonisolated static func colored(_ code: String, runs: [HighlightRun], palette: [Color], inParts: Bool) async -> HighlightedCode {
        var result = AttributedString()
        let utf16 = code.utf16
        var position = utf16.startIndex
        var offset = 0
        for run in runs.sorted(by: { $0.location < $1.location }) where run.location >= offset {
            guard let start = utf16.index(position, offsetBy: run.location - offset, limitedBy: utf16.endIndex),
                  let end = utf16.index(start, offsetBy: run.length, limitedBy: utf16.endIndex) else { break }
            if position < start { result += AttributedString(code[position..<start]) }
            var piece = AttributedString(code[start..<end])
            piece.swiftUI.foregroundColor = palette[Int(run.scope.rawValue)]
            result += piece
            position = end
            offset = run.location + run.length
        }
        if position < utf16.endIndex { result += AttributedString(code[position...]) }
        return HighlightedCode(code: code, text: result, parts: inParts ? GrowingCode.split(result, firstID: 0) : [])
    }
}

struct HighlightedCode: Sendable {
    var code: String
    var text: AttributedString
    /// `text` as split by `GrowingCode`, or empty for a finished block. Splitting a long block is slow, so
    /// it happens with the highlighting, off the main thread.
    var parts: [CodePart] = []
}

/// The editor's syntax colours. They are dynamic AppKit colours, so they follow light and dark
/// without highlighting again.
@MainActor
private enum SyntaxPalette {
    static let colors: [Color] = (0...SyntaxScope.deletion.rawValue).map { raw in
        SyntaxScope(rawValue: raw).map { Color(nsColor: EditorTheme.color(for: $0)) } ?? .primary
    }
}
