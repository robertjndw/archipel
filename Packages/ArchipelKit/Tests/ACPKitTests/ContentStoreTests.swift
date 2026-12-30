@testable import ACPKit
import Foundation
import Testing

struct ContentStoreTests {
    private let old = String(repeating: "let a = \"é\"\n", count: 4000)
    private let new = String(repeating: "let b = 2\n", count: 4000)

    private func edit(_ id: String, status: ToolCallStatus = .completed) -> SessionUpdate {
        .toolCall(ToolCall(
            toolCallId: id, title: id, kind: .edit, status: status, content: [.diff(path: "/\(id)", oldText: old, newText: new)],
            rawInput: ["command": "keep", "new_string": .string(new)], rawOutput: .string(old)
        ))
    }

    /// What a chat does with the contents, without its queues.
    private func store(_ transcript: inout ChatTranscript, beyond budget: Int, in store: ContentStore) -> Int {
        let (contents, kept) = transcript.takeOldContents(beyond: budget)
        transcript.replace(contents.compactMap { old in old.stored(in: store).map { (old, $0) } })
        return kept
    }

    @Test func contentsComeBackFromTheDiskAsTheyWere() throws {
        let store = try #require(ContentStore())
        let contents: [ToolCallContent] = [
            .content(.text(old)), .content(.image(data: new, mimeType: "image/png", uri: "file:///a.png")),
            .diff(path: "/a", oldText: old, newText: new), .diff(path: "/b", oldText: nil, newText: new), .diff(path: "/c", oldText: "", newText: new),
        ]
        for content in contents {
            guard case let .stored(stored)? = content.stored(in: store) else {
                Issue.record("not stored: \(content.weight)")
                continue
            }
            #expect(stored.load() == content)
            #expect(ToolCallContent.stored(stored).weight < 1000)
        }
    }

    @Test func onlyOldFinishedCallsLeaveMemory() throws {
        let store = try #require(ContentStore())
        var transcript = ChatTranscript()
        transcript.apply(edit("running", status: .inProgress))
        for number in 0..<20 { transcript.apply(edit("e\(number)")) }
        let one = try #require(transcript.toolCall(id: "e0")).weight
        let kept = self.store(&transcript, beyond: 3 * one + 1000, in: store)

        let isStored = transcript.items.compactMap(\.toolCallValue).map { if case .stored = $0.content[0] { true } else { false } }
        #expect(isStored == [false] + Array(repeating: true, count: 17) + Array(repeating: false, count: 3))
        #expect(kept < 6 * one)
        #expect(abs(kept - transcript.weight) < 30_000)
        let first = try #require(transcript.toolCall(id: "e0"))
        guard case let .stored(content) = first.content[0] else { return }
        #expect(content.load() == .diff(path: "/e0", oldText: old, newText: new))
        #expect(first.rawInput?["command"] == "keep")

        // Another go finds nothing more to do.
        #expect(transcript.takeOldContents(beyond: 3 * one + 1000).contents.isEmpty)
    }

    @Test func aSubagentsContentsLeaveMemoryToo() throws {
        let store = try #require(ContentStore())
        var transcript = ChatTranscript()
        transcript.sessionID = "s"
        transcript.apply(.subagent(SubagentUpdate(sessionId: "a", state: .set(.running))), from: "s")
        transcript.apply(edit("e"), from: "a")
        _ = self.store(&transcript, beyond: 0, in: store)
        guard case .stored? = transcript.toolCall(id: "e", in: "a")?.content.first else {
            Issue.record("still in memory")
            return
        }
    }

    @Test func contentThatChangedMeanwhileIsLeftAlone() throws {
        let store = try #require(ContentStore())
        var transcript = ChatTranscript()
        transcript.apply(edit("e"))
        let (contents, _) = transcript.takeOldContents(beyond: 0)
        transcript.apply(.toolCallUpdate(ToolCallUpdate(toolCallId: "e", content: [.content(.text("newer"))])))
        transcript.replace(contents.compactMap { old in old.stored(in: store).map { (old, $0) } })
        #expect(transcript.toolCall(id: "e")?.content == [.content(.text("newer"))])
    }
}
