@testable import ACPKit
import Foundation
import Testing

/// The drafts in `ACPDraft.swift`. Fixtures follow the unstable schema and the RFD; none is a
/// capture yet, hence `spec`.
struct ACPDraftTests {
    static let specSuggestions = #"""
    {"sessionUpdate":"prompt_suggestions_update","suggestions":[
     {"prompt":[{"type":"text","text":"Run the test suite and fix what breaks"}]},
     {"prompt":[{"type":"text","text":"Add tests for "},{"type":"resource_link","uri":"file:///home/user/project/src/parser.rs","name":"parser.rs"}],"_meta":null}
    ],"_meta":{"x":1}}
    """#

    private func update(_ json: String) throws -> SessionUpdate {
        try decode(SessionUpdate.self, json.replacingOccurrences(of: "\n", with: ""))
    }

    private func suggestions(_ json: String) throws -> [PromptSuggestion]? {
        try update(json).draftPromptSuggestions
    }

    // MARK: Parsing

    @Test func theSpecShapeDecodesInOrder() throws {
        let parsed = try #require(try suggestions(Self.specSuggestions))
        #expect(parsed == [
            PromptSuggestion(prompt: [.text("Run the test suite and fix what breaks")]),
            PromptSuggestion(prompt: [
                .text("Add tests for "),
                .resourceLink(ResourceLink(uri: "file:///home/user/project/src/parser.rs", name: "parser.rs")),
            ]),
        ])
    }

    @Test func theUpdateStaysUnknownToEverythingElse() throws {
        let decoded = try update(Self.specSuggestions)
        guard case let .unknown(kind, _) = decoded else {
            Issue.record("Expected the draft to arrive as an unknown update, got \(decoded)")
            return
        }
        #expect(kind == "prompt_suggestions_update")
        // It goes back out as it came.
        #expect(try decode(SessionUpdate.self, jsonString(decoded)) == decoded)
    }

    @Test func otherUpdatesHaveNoSuggestions() throws {
        #expect(try update(UpdateSamples.agentChunk).draftPromptSuggestions == nil)
        #expect(try suggestions(#"{"sessionUpdate":"cursor_update","suggestions":[]}"#) == nil)
    }

    @Test func anEmptyListWithdrawsTheSuggestions() throws {
        #expect(try suggestions(#"{"sessionUpdate":"prompt_suggestions_update","suggestions":[]}"#) == [])
    }

    @Test func aSuggestionThatCannotBeReadGoesAndTheRestStay() throws {
        let parsed = try suggestions(#"""
        {"sessionUpdate":"prompt_suggestions_update","suggestions":[
         {"prompt":[]},
         {"prompt":[{"type":"text"}]},
         {"prompt":[{"type":"text","text":"kept"},{"type":"text","text":7}]},
         {"text":"the shape before the RFD settled"},
         "not an object",
         {"prompt":"not a list"},
         {"prompt":[{"type":"text","text":"Explain that again"}]},
         {"prompt":[{"type":"hologram","depth":3}]}
        ]}
        """#)
        #expect(parsed == [
            PromptSuggestion(prompt: [.text("Explain that again")]),
            PromptSuggestion(prompt: [.unknown(["type": "hologram", "depth": 3])]),
        ])
    }

    @Test func anUpdateWithoutAListIsAnEmptyOne() throws {
        #expect(try suggestions(#"{"sessionUpdate":"prompt_suggestions_update"}"#) == [])
        #expect(try suggestions(#"{"sessionUpdate":"prompt_suggestions_update","suggestions":null}"#) == [])
        #expect(try suggestions(#"{"sessionUpdate":"prompt_suggestions_update","suggestions":{"prompt":[]}}"#) == [])
    }

    @Test func onlyAnEmptyMarkerIsAdvertised() throws {
        let capabilities = ACPClient.capabilities(for: .promptSuggestions, rendersTerminalOutput: false)
        let encoded = try JSONValue(encoding: capabilities)
        // Text and resource links only: no image, audio or embedded context sub-flags.
        #expect(encoded["session"] == ["promptSuggestions": [:]])
    }

    // MARK: The transcript

    private static func suggesting(_ texts: String...) -> SessionUpdate {
        let suggestions = texts.map { text -> JSONValue in ["prompt": [["type": "text", "text": .string(text)]]] }
        return .unknown(kind: "prompt_suggestions_update", raw: ["sessionUpdate": "prompt_suggestions_update", "suggestions": .array(suggestions)])
    }

    @Test func eachUpdateReplacesTheList() {
        var transcript = ChatTranscript()
        #expect(transcript.promptSuggestions.isEmpty)
        transcript.apply(Self.suggesting("one", "two"))
        #expect(transcript.promptSuggestions.map(\.prompt) == [[.text("one")], [.text("two")]])
        transcript.apply(Self.suggesting("three"))
        #expect(transcript.promptSuggestions.map(\.prompt) == [[.text("three")]])
        transcript.apply(Self.suggesting())
        #expect(transcript.promptSuggestions.isEmpty)
        // They are not part of the conversation.
        #expect(transcript.items.isEmpty)
    }

    @Test func replayedSuggestionsAreIgnored() {
        var transcript = ChatTranscript()
        transcript.beginReplay()
        transcript.apply(Self.suggesting("from history"))
        transcript.endReplay()
        #expect(transcript.promptSuggestions.isEmpty)
        transcript.apply(Self.suggesting("after the load"))
        #expect(transcript.promptSuggestions.count == 1)
    }

    @Test func aPromptClearsTheList() {
        var transcript = ChatTranscript()
        transcript.apply(Self.suggesting("one"))
        transcript.appendUserPrompt([.text("something else")])
        #expect(transcript.promptSuggestions.isEmpty)
    }

    @Test func theTurnEndingKeepsTheList() {
        var transcript = ChatTranscript()
        transcript.apply(Self.suggesting("one"))
        transcript.endTurn(.endTurn)
        #expect(transcript.promptSuggestions.count == 1)
    }

    @Test func theAgentGoingClearsTheList() {
        var transcript = ChatTranscript()
        transcript.apply(Self.suggesting("one"))
        transcript.endBackgroundWork()
        #expect(transcript.promptSuggestions.isEmpty)
        transcript.apply(Self.suggesting("two"))
        transcript.dropPromptSuggestions()
        #expect(transcript.promptSuggestions.isEmpty)
    }

    @Test func aSubagentsSuggestionsStayOutOfTheChat() {
        var transcript = ChatTranscript()
        transcript.sessionID = "main"
        _ = transcript.apply(Self.suggesting("someone else's"), from: "stranger")
        #expect(transcript.promptSuggestions.isEmpty)
        _ = transcript.apply(Self.suggesting("ours"), from: "main")
        #expect(transcript.promptSuggestions.count == 1)
    }
}
