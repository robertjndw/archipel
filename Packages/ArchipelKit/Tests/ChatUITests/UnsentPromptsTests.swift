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

    /// The files are read before the agent gets the prompt, which can take a while.
    @Test func aPromptBeingPutTogetherIsKeptOverAQuit() async throws {
        let harness = ChatHarness()
        try await harness.start()
        harness.session.draft = "Look"
        harness.session.attachments = [file]
        #expect(harness.session.send())
        harness.session.draft = "Next"
        #expect(harness.session.send())
        harness.session.draft = "Half typed"
        #expect(harness.session.runningPrompt?.blocks == nil)
        #expect(UnsentPrompts().all(with: [(id, harness.session)]) == [
            id: UnsentPrompt(text: "Look\n\nNext\n\nHalf typed", attachments: [file]),
        ])
        let agent = try harness.agent()
        harness.session.terminateNow()
        try await Task.sleep(for: .milliseconds(100))
        #expect(agent.requests(ACPMethod.sessionPrompt).isEmpty)
    }

    /// A copy made while the prompt was put together would bring it back after a crash.
    @Test func theOwnerHearsWhenItIsNoLongerUnsent() async throws {
        let harness = ChatHarness()
        try await harness.start()
        harness.session.draft = "Look"
        harness.session.attachments = [file]
        #expect(harness.session.send())
        #expect(!harness.events.contains(.unsentTextTaken))
        #expect(harness.session.unsentPrompt != nil)
        try await waitUntil("it says so") { harness.events.contains(.unsentTextTaken) }
        #expect(harness.session.unsentPrompt == nil)
        try await waitUntil("the agent has it") { try! harness.agent().requests(ACPMethod.sessionPrompt).count == 1 }
        await harness.session.shutDown()
    }

    /// The old agent must not get a prompt that waits in the next chat's composer.
    @Test func aRestartTakesAPromptBackThatIsBeingPutTogether() async throws {
        let harness = ChatHarness()
        try await harness.start()
        harness.session.draft = "Look"
        harness.session.attachments = [file]
        #expect(harness.session.send())
        var prompts = UnsentPrompts()
        prompts.take(from: harness.session, of: id)
        #expect(harness.session.transcript.items.isEmpty)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try harness.agent().requests(ACPMethod.sessionPrompt).isEmpty)
        await harness.session.shutDown()
        let next = emptyChat()
        prompts.give(to: next, of: id)
        #expect(next.draft == "Look")
        #expect(next.attachments == [file])
    }

    @Test func aFirstMessageThatNeverWentOutIsADraftAheadOfWhatWasTyped() {
        var prompts = UnsentPrompts()
        prompts.add("  \n", to: id)
        #expect(prompts.all(with: []).isEmpty)
        prompts.add("Fix the issue", to: id)
        let chat = emptyChat()
        chat.draft = "Typed"
        #expect(prompts.all(with: [(id, chat)]) == [id: UnsentPrompt(text: "Fix the issue\n\nTyped")])
        prompts.take(from: chat, of: id)
        let next = emptyChat()
        prompts.give(to: next, of: id)
        #expect(next.draft == "Fix the issue\n\nTyped")
        #expect(!next.isTurnRunning && next.transcript.items.isEmpty)
    }

    @Test func aFileThatIsGoneIsNamedOnceTheChatHasStarted() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "restored-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let there = folder.appending(path: "there.png")
        try Data([1]).write(to: there)
        let gone = folder.appending(path: "gone.png")
        let unmounted = URL(filePath: "/Volumes/\(UUID().uuidString)/far.png")
        var prompts = UnsentPrompts([id: UnsentPrompt(text: "Look", attachments: [there, gone, unmounted])])
        let harness = ChatHarness()
        prompts.give(to: harness.session, of: id)
        // The check only reports back once the main thread is free.
        #expect(harness.session.attachments == [there, gone, unmounted])
        try await harness.start()
        try await waitUntil("it is named") { harness.session.notice?.contains("gone.png") == true }
        #expect(harness.session.attachments == [there, unmounted])
        #expect(harness.session.draft == "Look")
        await harness.session.shutDown()
    }

    /// A retry clears the notice, so it must not be shown before the chat is ready.
    @Test func aFileThatIsGoneIsStillNamedAfterAFailedStart() async throws {
        let gone = FileManager.default.temporaryDirectory.appending(path: "gone-\(UUID().uuidString).png")
        var script = ScriptedAgent.Script()
        script.newSession = [.error(-32603, "Not now")]
        let harness = ChatHarness(script: script)
        var prompts = UnsentPrompts([id: UnsentPrompt(text: "Look", attachments: [gone])])
        prompts.give(to: harness.session, of: id)
        await harness.session.start()
        try #require(!harness.session.phase.isReady && !harness.session.phase.isStarting)
        // Long enough for the check to finish.
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.session.attachments == [gone])
        harness.editTemplate { $0.newSession = [.result(["sessionId": "s-new"])] }
        await harness.session.retry()
        try await waitUntil("it is named") { harness.session.notice?.contains(gone.lastPathComponent) == true }
        #expect(harness.session.attachments.isEmpty && harness.session.phase == .ready)
        await harness.session.shutDown()
    }

    /// The new agent has ended by the time the prompt is sent again.
    @Test func aRefusedPromptThatCannotGoOutAgainComesBack() async throws {
        let harness = ChatHarness()
        try await harness.start()
        harness.session.transcript.appendUserPrompt([.text("Look")])
        harness.session.draft = "Typed"
        // Still in the inbox, as if the connection had just closed and the main thread was busy.
        #expect(harness.session.inbox?.append(.closed(.endOfStream)) == .drain)
        #expect(!harness.session.resubmit([.text("Look")], from: QueuedPrompt(text: "Look", attachments: [file])))
        #expect(harness.session.draft == "Look\n\nTyped")
        #expect(harness.session.attachments == [file])
        #expect(harness.session.transcript.items.isEmpty && !harness.session.isTurnRunning)
        await harness.session.shutDown()
    }

    @Test func aFileOutOfReachIsNotLost() throws {
        let volumes = FileManager.default.temporaryDirectory.appending(path: "volumes-\(UUID().uuidString)", directoryHint: .isDirectory)
        let mounted = volumes.appending(path: "Mounted", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: mounted, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: volumes) }
        let file = mounted.appending(path: "a.txt")
        try Data().write(to: file)
        #expect(!ChatSession.isLost(file, volumes: volumes))
        #expect(ChatSession.isLost(mounted.appending(path: "b.txt"), volumes: volumes))
        #expect(!ChatSession.isLost(volumes.appending(path: "Away/a.txt"), volumes: volumes))
        #expect(ChatSession.isLost(volumes.deletingLastPathComponent().appending(path: "no-\(UUID().uuidString)/a.txt"), volumes: volumes))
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
