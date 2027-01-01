@testable import EditorUI
import Foundation
import Testing
import TestSupport

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CodeHighlightingTests {
    /// Marks all of a text as a keyword and notes what it was asked for.
    private func highlighting(cache: HighlightCache) -> (CodeHighlighting, Locked<[String]>) {
        let asked = Locked<[String]>([])
        let highlighting = CodeHighlighting(cache: cache) { text, _ in
            asked.withLock { $0.append(text) }
            return [HighlightRun(location: 0, length: text.utf16.count, scope: .keyword)]
        }
        return (highlighting, asked)
    }

    @Test func aBlockGetsItsColorsWhileItKeepsGrowing() async throws {
        let cache = HighlightCache()
        let (highlighting, asked) = highlighting(cache: cache)
        var code = ""
        // Never still for long enough to count as a pause.
        try await waitUntil("a longer start is colored") {
            code += "let a = 1\n"
            highlighting.show(.init(code: code, language: "swift"), isGrowing: true)
            return asked.withLock { $0.count } > 2 && highlighting.highlighted?.code == asked.withLock { $0.last }
        }
        // Not once per piece.
        #expect(asked.withLock { $0.count } < code.split(separator: "\n").count)
        #expect(cache[.init(code: highlighting.highlighted!.code, language: "swift")] == nil)

        let key = HighlightCache.Key(code: code + "done", language: "swift")
        highlighting.show(key, isGrowing: false)
        try await waitUntil("all of it is colored") { highlighting.highlighted?.code == key.code }
        #expect(cache[key]?.text == highlighting.highlighted?.text)
    }

    /// A pass over a short block ends long before the next piece arrives. That piece still has to wait.
    @Test func aPieceThatComesLateStartsNoPassOfItsOwn() async throws {
        let (highlighting, asked) = highlighting(cache: HighlightCache())
        let start = ContinuousClock.now
        highlighting.show(.init(code: "let a = 1\n", language: "swift"), isGrowing: true)
        try await waitUntil("the first piece is colored") { highlighting.highlighted != nil }
        // Gives the code that runs after a pass time to finish.
        try await Task.sleep(for: .milliseconds(20))
        highlighting.show(.init(code: "let a = 1\nlet b", language: "swift"), isGrowing: true)
        try await waitUntil("the second one is asked for") { asked.withLock { $0.count } == 2 }
        #expect(start.duration(to: .now) >= .milliseconds(300))

        // The last piece doesn't wait.
        let key = HighlightCache.Key(code: "let a = 1\nlet b = 2", language: "swift")
        highlighting.show(key, isGrowing: false)
        try await waitUntil("all of it is colored") { highlighting.highlighted?.code == key.code }
    }

    @Test func aBlockSeenBeforeHasItsColorsAtOnce() async throws {
        let cache = HighlightCache()
        let key = HighlightCache.Key(code: "let a = 1", language: "swift")
        let (first, _) = highlighting(cache: cache)
        #expect(first.colors(for: key, isGrowing: false) == nil)
        first.show(key, isGrowing: false)
        try await waitUntil("it is colored") { cache[key] != nil }
        let (second, asked) = highlighting(cache: cache)
        #expect(second.colors(for: key, isGrowing: false)?.code == key.code)
        // The views have the colors already, so nothing is published.
        second.show(key, isGrowing: false)
        #expect(second.highlighted == nil)
        #expect(second.colors(for: key, isGrowing: false)?.code == key.code)
        #expect(asked.withLock { $0 }.isEmpty)
    }
}
