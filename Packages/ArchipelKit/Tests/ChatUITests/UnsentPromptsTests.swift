import ACPKit
import ArchipelCore
import Foundation
import Testing
@testable import ChatUI

@MainActor
struct UnsentPromptsTests {
    private let id = Session.ID()
    private let file = URL(filePath: "/repo/a.swift")
    private let otherFile = URL(filePath: "/repo/b.swift")

    private func emptyChat() -> ChatSession { ChatSession(previewAgentName: "Agent", phase: .ready) }

    @Test func aRestartKeepsWhatWasTypedAndQueued() async throws {
        let harness = ChatHarness()
        try await harness.start()
        try await harness.send("Go")
        harness.session.draft = "First"
        harness.session.attachments = [file]
        #expect(harness.session.send())
        harness.session.draft = "Second"
        #expect(harness.session.send())
        harness.session.draft = "Half typed"
        harness.session.attachments = [otherFile]

        var prompts = UnsentPrompts()
        prompts.take(from: harness.session, of: id)
        await harness.session.shutDown()
        let next = ChatHarness()
        prompts.give(to: next.session, of: id)
        #expect(next.session.draft == "First\n\nSecond\n\nHalf typed")
        #expect(next.session.attachments == [file, otherFile])
        try await next.start()
        #expect(next.session.canSend)
        await next.session.shutDown()
    }

    /// A quit can be cancelled after it was asked what there is.
    @Test func lookingChangesNothing() async throws {
        let harness = ChatHarness()
        try await harness.start()
        try await harness.send("Go")
        harness.session.draft = "First"
        harness.session.attachments = [file]
        #expect(harness.session.send())
        harness.session.draft = "Half typed"
        harness.session.attachments = [file, otherFile]

        let prompts = UnsentPrompts([id: UnsentPrompt(text: "Before")])
        #expect(prompts.all(with: [(id, harness.session)]) == [
            id: UnsentPrompt(text: "Before\n\nFirst\n\nHalf typed", attachments: [file, otherFile]),
        ])
        #expect(harness.session.queuedPrompts.map(\.text) == ["First"])
        #expect(harness.session.draft == "Half typed")
        #expect(harness.session.isTurnRunning)
        await harness.session.shutDown()
    }

    @Test func aPromptThatWasSentIsNotKept() async throws {
        let harness = ChatHarness()
        try await harness.start()
        try await harness.send("Go")
        #expect(UnsentPrompts().all(with: [(id, harness.session)]).isEmpty)
        await harness.session.shutDown()
    }

    @Test func aCrashDoesNotLoseTheQueue() async throws {
        let harness = ChatHarness()
        try await harness.start()
        try await harness.send("Go")
        harness.session.draft = "Next"
        #expect(harness.session.send())
        try harness.agent().close()
        try await waitUntil("the chat ends") { harness.session.phase.ending != nil }

        var prompts = UnsentPrompts()
        prompts.take(from: harness.session, of: id)
        let next = emptyChat()
        prompts.give(to: next, of: id)
        #expect(next.draft == "Next")
    }

    @Test func aPromptRefusedForWantOfASignInComesAlong() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let promptID = try await harness.send("Refused")
        try harness.agent().failPrompt(promptID, code: JSONRPCError.authenticationRequired, message: "Authentication required")
        try await waitUntil("it asks for a sign-in") { harness.session.phase.failure != nil }
        #expect(UnsentPrompts().all(with: [(id, harness.session)]) == [id: UnsentPrompt(text: "Refused")])

        var prompts = UnsentPrompts()
        prompts.take(from: harness.session, of: id)
        await harness.session.shutDown()
        let next = emptyChat()
        prompts.give(to: next, of: id)
        #expect(next.draft == "Refused")
    }

    @Test func itWaitsForTheNextChatAndIsGivenOnce() {
        var prompts = UnsentPrompts()
        let chat = emptyChat()
        chat.draft = "Later"
        prompts.take(from: chat, of: id)
        // Another session's chat gets nothing of it.
        let stranger = emptyChat()
        prompts.give(to: stranger, of: Session.ID())
        #expect(stranger.draft.isEmpty)

        let next = emptyChat()
        prompts.give(to: next, of: id)
        #expect(next.draft == "Later")
        let third = emptyChat()
        prompts.give(to: third, of: id)
        #expect(third.draft.isEmpty)
    }

    @Test func theTabThatHasTheConversationNowGetsIt() {
        var prompts = UnsentPrompts()
        let chat = emptyChat()
        chat.draft = "Mine"
        chat.attachments = [file]
        prompts.take(from: chat, of: id)
        let holder = Session.ID()
        prompts.move(from: id, to: holder)
        let open = emptyChat()
        open.draft = "Typed there"
        prompts.give(to: open, of: holder)
        #expect(open.draft == "Typed there\n\nMine")
        #expect(open.attachments == [file])
    }
}
