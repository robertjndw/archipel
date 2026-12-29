import ACPKit
@testable import ChatUI
import CoreGraphics
import Foundation
import Testing

/// Old images and file texts of a chat go to disk, and nothing it shows changes.
@MainActor
@Suite(.timeLimit(.minutes(5)))
struct ChatContentsTests {
    @Test func aLongChatKeepsItsOldContentsOnDisk() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let (session, agent) = (harness.session, try harness.agent())
        // A valid base64 text, and different for each call.
        func image(_ number: Int) -> String { String(repeating: "AAA\(number)", count: 1 << 20) }
        func send(_ number: Int) throws {
            try agent.update("s-new", #"{"sessionUpdate":"tool_call","toolCallId":"i\#(number)","title":"Screenshot","kind":"other","status":"completed","content":[{"type":"content","content":{"type":"image","mimeType":"image/png","data":"\#(image(number))"}}]}"#)
        }
        try send(0)
        try await waitUntil("the first image is there") { session.transcript.toolCall(id: "i0") != nil }
        let before = try #require(session.transcript.toolCall(id: "i0")?.images.first)
        let shown = session.imageCache.entry(for: before)
        #expect(session.contentStore == nil)

        for number in 1...9 { try send(number) }
        try await waitUntil("the first image is on disk", timeout: .seconds(120)) {
            guard case .stored? = session.transcript.toolCall(id: "i0")?.content.first else { return false }
            return true
        }
        let call = try #require(session.transcript.toolCall(id: "i0"))
        let after = try #require(call.images.first)
        #expect(call.hasDetails)
        #expect(after != before && after.data.load() == image(0))
        // The row goes on with what it has, instead of loading once more.
        #expect(session.imageCache.entry(for: after) === shown)
        try await waitUntil("the last image is there", timeout: .seconds(120)) { session.transcript.toolCall(id: "i9") != nil && !session.isStoringContents }
        guard case .content? = session.transcript.toolCall(id: "i9")?.content.first else {
            Issue.record("the newest image has to stay in memory")
            return
        }
        await session.shutDown()
    }

    @Test func aStoredDiffAndTextShowAndAreFound() async throws {
        let store = try #require(ContentStore())
        let filler = String(repeating: "same line\n", count: 3000)
        let contents: [ToolCallContent] = [.diff(path: "/a.swift", oldText: filler, newText: filler + "needle\n"), .content(.text(filler + "thread\n"))]
        var transcript = ChatTranscript()
        transcript.apply(.toolCall(ToolCall(toolCallId: "e", title: "Edit", kind: .edit, status: .completed, content: contents)))
        let plain = try #require(transcript.toolCall(id: "e"))
        let (old, _) = transcript.takeOldContents(beyond: 0)
        #expect(old.count == 2)
        transcript.replace(old.compactMap { piece in piece.stored(in: store).map { (piece, $0) } })

        let call = try #require(transcript.toolCall(id: "e"))
        #expect(call != plain)
        #expect(call.hasDetails && call.textContent == plain.textContent)
        #expect(call.diffs.map(\.path) == ["/a.swift"])
        #expect(LineDiff.analysis(of: call.diffs[0]) == LineDiff.analysis(of: plain.diffs[0]))
        #expect(ChatFindSearch.fields(of: .toolCall(call), workingDirectory: nil) == ChatFindSearch.fields(of: .toolCall(plain), workingDirectory: nil))
        let entry = DiffCache().entry(for: call.diffs[0].texts)
        try await waitUntil("the diff is worked out") { entry.analysis != nil }
        #expect(entry.analysis?.stats == LineDiff.Stats(added: 1, removed: 0))
    }

    @Test func theCompletionListGrowsWithTheZoom() {
        #expect(CompletionList.height(for: 3, zoom: 1) == 102)
        #expect(CompletionList.height(for: 3, zoom: 2) == 192)
    }
}
