import ACPKit
@testable import ChatUI
import Foundation
import Testing

/// The composer's side of the agent's prompt suggestions, a protocol draft. See
/// `PromptSuggestion.swift`.
@Suite
struct PromptSuggestionTests {
    private func suggestion(_ blocks: ContentBlock...) -> PromptSuggestion {
        PromptSuggestion(prompt: blocks)
    }

    private func offered(_ texts: [String]) -> [ChatPromptSuggestion] {
        texts.enumerated().map { ChatPromptSuggestion(id: $0.offset, text: $0.element) }
    }

    // MARK: What is offered

    @Test func textBlocksJoinIntoOneSuggestion() {
        let result = ChatPromptSuggestion.offered([suggestion(.text("Run the "), .text("tests"))])
        #expect(result == [ChatPromptSuggestion(id: 0, text: "Run the tests")])
    }

    @Test func aSuggestionWithAnythingButTextIsNotOffered() {
        let link = ResourceLink(uri: "file:///repo/parser.rs", name: "parser.rs")
        let result = ChatPromptSuggestion.offered([
            suggestion(.text("Add tests for "), .resourceLink(link)),
            suggestion(.image(data: "AAAA", mimeType: "image/png")),
            suggestion(.unknown(["type": "hologram"])),
            suggestion(.text("Explain that again")),
        ])
        #expect(result.map(\.text) == ["Explain that again"])
        // Numbered among what is offered, so the first one shown is always 0.
        #expect(result.map(\.id) == [0])
    }

    @Test func emptyAndRepeatedSuggestionsAreNotOffered() {
        let result = ChatPromptSuggestion.offered([
            suggestion(.text("")),
            suggestion(.text("  \n\t ")),
            suggestion(.text("Ship it")),
            suggestion(.text(" Ship it\n")),
        ])
        #expect(result.map(\.text) == ["Ship it"])
    }

    @Test func theTextIsWhatSomeoneCouldHaveTyped() {
        #expect(ChatPromptSuggestion.typeable("  Fix the build  ") == "Fix the build")
        #expect(ChatPromptSuggestion.typeable("Fix the build\n\nthen run the tests\r\n") == "Fix the build then run the tests")
        #expect(ChatPromptSuggestion.typeable("Say\u{7}\u{1B}[31m hi\tthere") == "Say[31m hi there")
        // Joiners and other format characters are part of what was written.
        #expect(ChatPromptSuggestion.typeable("Thanks 👩‍💻") == "Thanks 👩‍💻")
    }

    @Test func absurdlyLongSuggestionsAreNotOffered() {
        let long = String(repeating: "a", count: ChatPromptSuggestion.maximumLength + 1)
        let edge = String(repeating: "b", count: ChatPromptSuggestion.maximumLength)
        #expect(ChatPromptSuggestion.offered([suggestion(.text(long)), suggestion(.text(edge))]).map(\.text) == [edge])
    }

    @Test func atMostAFewAreOffered() {
        let many = (1...9).map { suggestion(.text("Option \($0)")) }
        #expect(ChatPromptSuggestion.offered(many).count == ChatPromptSuggestion.maximumCount)
    }

    // MARK: When the ghost shows

    @Test func theGhostShowsOnlyInAnIdleEmptyComposer() {
        #expect(SuggestionVisibility().allowsSuggestion)
        let hiding: [(String, (inout SuggestionVisibility) -> Void)] = [
            ("not ready", { $0.isReady = false }),
            ("something typed or attached", { $0.isComposerEmpty = false }),
            ("a turn running", { $0.isTurnRunning = true }),
            ("a permission or question open", { $0.isAwaitingUser = true }),
            ("prompts queued", { $0.hasQueuedPrompts = true }),
            ("a command hint showing", { $0.hasCommandHint = true }),
            ("the history panel open", { $0.isHistoryVisible = true }),
            ("Find open", { $0.isFindVisible = true }),
            ("the host's own placeholder", { $0.hasHostPlaceholder = true }),
        ]
        for (reason, change) in hiding {
            var visibility = SuggestionVisibility()
            change(&visibility)
            #expect(!visibility.allowsSuggestion, "Shown with \(reason)")
        }
    }

    @MainActor
    @Test func theSessionShowsTheFirstSuggestionWhenNothingElseIsGoingOn() {
        var transcript = ChatTranscript()
        transcript.apply(.unknown(kind: "prompt_suggestions_update", raw: [
            "sessionUpdate": "prompt_suggestions_update",
            "suggestions": [["prompt": [["type": "text", "text": "First"]]], ["prompt": [["type": "text", "text": "Second"]]]],
        ]))
        let session = ChatSession(previewAgentName: "Claude Code", phase: .ready, transcript: transcript)
        let plain = ChatPresentation()
        #expect(SuggestionVisibility.shown(session.promptSuggestions, in: session, presentation: plain, hasCommandHint: false)?.text == "First")
        #expect(SuggestionVisibility.shown(session.promptSuggestions, in: session, presentation: ChatPresentation(composerPlaceholder: "Describe the task"), hasCommandHint: false) == nil)
        session.draft = "F"
        #expect(SuggestionVisibility.shown(session.promptSuggestions, in: session, presentation: plain, hasCommandHint: false) == nil)
        session.draft = ""
        session.attachments = [URL(filePath: "/repo/a.png")]
        #expect(SuggestionVisibility.shown(session.promptSuggestions, in: session, presentation: plain, hasCommandHint: false) == nil)
    }

    @Test func voiceOverHearsTheSuggestionWithTheComposer() {
        #expect(SuggestionCycle.accessibilityLabel(placeholder: "Message Claude", suggestion: nil) == "Message Claude")
        let shown = ChatPromptSuggestion(id: 0, text: "Run the tests")
        #expect(SuggestionCycle.accessibilityLabel(placeholder: "Message Claude", suggestion: shown)
            == "Message Claude. Suggestion: Run the tests, press Tab to accept")
    }

    // MARK: Tab

    @Test func tabPutsTheFirstSuggestionIntoTheEmptyDraft() {
        var cycle = SuggestionCycle()
        #expect(cycle.advance(draft: "", suggestions: offered(["one", "two"])) == "one")
        #expect(cycle.shown == SuggestionCycle.Shown(index: 0, text: "one"))
    }

    @Test func tabAgainGoesRoundTheSuggestionsWhileTheDraftIsUnchanged() {
        let suggestions = offered(["one", "two", "three"])
        var cycle = SuggestionCycle()
        var draft = cycle.advance(draft: "", suggestions: suggestions) ?? ""
        var seen = [draft]
        for _ in 0..<3 {
            #expect(cycle.canCycle(draft: draft, suggestions: suggestions))
            draft = cycle.advance(draft: draft, suggestions: suggestions) ?? ""
            seen.append(draft)
        }
        #expect(seen == ["one", "two", "three", "one"])
    }

    @Test func anEditEndsTheCycle() {
        let suggestions = offered(["one", "two"])
        var cycle = SuggestionCycle()
        _ = cycle.advance(draft: "", suggestions: suggestions)
        #expect(!cycle.canCycle(draft: "one!", suggestions: suggestions))
        #expect(cycle.advance(draft: "one!", suggestions: suggestions) == nil)
        // Not even a draft that happens to read like another suggestion.
        #expect(cycle.advance(draft: "two", suggestions: suggestions) == nil)
    }

    @Test func aSingleSuggestionHasNothingToCycleTo() {
        let suggestions = offered(["only"])
        var cycle = SuggestionCycle()
        #expect(cycle.advance(draft: "", suggestions: suggestions) == "only")
        #expect(!cycle.canCycle(draft: "only", suggestions: suggestions))
    }

    @Test func aNewListEndsTheCycle() {
        var cycle = SuggestionCycle()
        _ = cycle.advance(draft: "", suggestions: offered(["one", "two"]))
        #expect(!cycle.canCycle(draft: "one", suggestions: offered(["other", "one"])))
        #expect(!cycle.canCycle(draft: "one", suggestions: []))
        #expect(cycle.advance(draft: "", suggestions: []) == nil)
    }
}

/// The two keys the suggestion adds, against everything else the composer's keys do.
@Suite
struct PromptSuggestionKeyTests {
    private func action(_ command: ComposerCommand, _ edit: (inout ComposerKeyContext) -> Void = { _ in }) -> ComposerAction {
        var context = ComposerKeyContext()
        edit(&context)
        return ComposerKeys.action(for: command, in: context)
    }

    private let showing: (inout ComposerKeyContext) -> Void = { $0.isSuggestionShowing = true }

    @Test func tabAndRightArrowTakeTheShowingSuggestion() {
        #expect(action(.tab, showing) == .acceptSuggestion)
        #expect(action(.right, showing) == .acceptSuggestion)
        // Without one they are a tab and a cursor move.
        #expect(action(.tab) == .passThrough)
        #expect(action(.right) == .passThrough)
        #expect(action(.left, showing) == .passThrough)
    }

    @Test func onlyTabGoesOnToTheNextSuggestion() {
        let cycling: (inout ComposerKeyContext) -> Void = { $0.canCycleSuggestion = true; $0.isDraftEmpty = false; $0.canSend = true }
        #expect(action(.tab, cycling) == .acceptSuggestion)
        // The draft is text now, and Right moves through it.
        #expect(action(.right, cycling) == .passThrough)
        // Return sends what Tab put there: the user took it.
        #expect(action(.newline(modified: false), cycling) == .send)
    }

    @Test func returnNeverSendsTheGhost() {
        #expect(action(.newline(modified: false), showing) == .swallow)
        #expect(action(.newline(modified: true), showing) == .insertNewline)
    }

    @Test func shiftTabStillCyclesTheMode() {
        #expect(action(.backtab) { $0.isSuggestionShowing = true; $0.canCycleMode = true } == .cycleMode)
        #expect(action(.backtab, showing) == .passThrough)
    }

    @Test func upStillRecallsAndEscapeStillDoesItsJobs() {
        #expect(action(.up) { $0.isSuggestionShowing = true; $0.canRecallOlder = true } == .recallPrompt(older: true))
        #expect(action(.escape) { $0.isSuggestionShowing = true } == .swallow)
        #expect(action(.escape) { $0.isSuggestionShowing = true; $0.isFindVisible = true } == .dismissFind)
        #expect(action(.escape) { $0.isSuggestionShowing = true; $0.isHistoryVisible = true } == .dismissHistory)
    }

    @Test func theQuestionCardKeepsItsKeys() {
        let both: (inout ComposerKeyContext) -> Void = { $0.isSuggestionShowing = true; $0.isQuestionOpen = true }
        #expect(action(.right, both) == .answerQuestion(.right))
        #expect(action(.left, both) == .answerQuestion(.left))
        #expect(action(.digit(2), both) == .answerQuestion(.digit(2)))
        #expect(action(.newline(modified: false), both) == .answerQuestion(.confirm))
        #expect(action(.space, both) == .answerQuestion(.space))
    }

    @Test func permissionKeysAreUntouched() {
        let both: (inout ComposerKeyContext) -> Void = {
            $0.isSuggestionShowing = true; $0.canAllowPermission = true; $0.canRejectPermission = true
        }
        #expect(action(.newline(modified: false), both) == .allowPermission)
        #expect(action(.escape, both) == .rejectPermission)
    }

    @Test func listsAndInputMethodsComeFirst() {
        #expect(action(.tab) { $0.isSuggestionShowing = true; $0.isCompletionVisible = true } == .acceptCompletion)
        #expect(action(.tab) { $0.canCycleSuggestion = true; $0.isCompletionVisible = true } == .acceptCompletion)
        #expect(action(.tab) { $0.isSuggestionShowing = true; $0.hasMarkedText = true } == .passThrough)
        #expect(action(.right) { $0.isSuggestionShowing = true; $0.hasMarkedText = true } == .passThrough)
    }
}

/// The suggestions through a real session and a scripted agent.
@MainActor
@Suite(.timeLimit(.minutes(3)))
struct PromptSuggestionSessionTests {
    private static let suggestions = #"""
    {"sessionUpdate":"prompt_suggestions_update","suggestions":[
     {"prompt":[{"type":"text","text":"Run the tests"}]},
     {"prompt":[{"type":"text","text":"Add tests for "},{"type":"resource_link","uri":"file:///repo/a.swift","name":"a.swift"}]},
     {"prompt":[{"type":"text","text":"Commit it"}]}
    ]}
    """#
    private static let withdrawn = #"{"sessionUpdate":"prompt_suggestions_update","suggestions":[]}"#

    @Test func suggestionsAfterATurnAreOfferedUntilTheNextPrompt() async throws {
        let harness = ChatHarness(features: .chat)
        try await harness.start()
        let agent = try harness.agent()
        let first = try await harness.send("Fix the bug")
        try agent.agentText("s-new", "Fixed.")
        try agent.finishPrompt(first)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        // Claude's adapter sends them once the turn's result is in, after the response.
        try agent.update("s-new", Self.suggestions)
        try await waitUntil("the suggestions arrive") { !harness.session.promptSuggestions.isEmpty }
        #expect(harness.session.promptSuggestions.map(\.text) == ["Run the tests", "Commit it"])
        #expect(SuggestionVisibility.shown(harness.session.promptSuggestions, in: harness.session, presentation: ChatPresentation(), hasCommandHint: false)?.text == "Run the tests")
        // Nothing was sent on their account.
        #expect(agent.requests(ACPMethod.sessionPrompt).count == 1)

        _ = try await harness.send("Something else")
        #expect(harness.session.promptSuggestions.isEmpty)
        await harness.session.shutDown()
    }

    @Test func anEmptyUpdateWithdrawsThem() async throws {
        let harness = ChatHarness(features: .chat)
        try await harness.start()
        let agent = try harness.agent()
        try agent.update("s-new", Self.suggestions)
        try await waitUntil("the suggestions arrive") { !harness.session.promptSuggestions.isEmpty }
        try agent.update("s-new", Self.withdrawn)
        try await waitUntil("they are withdrawn") { harness.session.promptSuggestions.isEmpty }
        await harness.session.shutDown()
    }

    @Test func aTurnStartedWithoutABubbleClearsThemToo() async throws {
        let harness = ChatHarness(features: .chat)
        try await harness.start()
        let agent = try harness.agent()
        try agent.update("s-new", Self.suggestions)
        try await waitUntil("the suggestions arrive") { !harness.session.promptSuggestions.isEmpty }
        #expect(harness.session.resubmit([.text("Resent after a sign-in")], from: nil))
        #expect(harness.session.promptSuggestions.isEmpty)
        await harness.session.shutDown()
    }

    @Test func historyBringsNoSuggestions() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(loadSession: true))
        script.replay = [
            #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Earlier"}}"#,
            Self.suggestions,
        ]
        let harness = ChatHarness(script: script, existingSessionID: "s-old", features: .chat)
        try await harness.start()
        #expect(harness.session.transcript.readableItems == ["agent: Earlier"])
        #expect(harness.session.promptSuggestions.isEmpty)

        try harness.agent().update("s-old", Self.suggestions)
        try await waitUntil("live suggestions arrive") { !harness.session.promptSuggestions.isEmpty }
        await harness.session.shutDown()
    }

    @Test func theAgentQuittingTakesThemAlong() async throws {
        let harness = ChatHarness(features: .chat)
        try await harness.start()
        let agent = try harness.agent()
        try agent.update("s-new", Self.suggestions)
        try await waitUntil("the suggestions arrive") { !harness.session.promptSuggestions.isEmpty }
        agent.close()
        try await waitUntil("the chat ends") { harness.session.phase.ending != nil }
        #expect(harness.session.promptSuggestions.isEmpty)
    }
}
