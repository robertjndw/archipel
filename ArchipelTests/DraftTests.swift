import ArchipelCore
import ChatUI
import Foundation
import Testing
@testable import Archipel

extension AppTests {
    struct DraftTests {
        private let id = PreviewFixtures.claudeSessionID
        private let model = AppModel.chatPreview(.empty)

        @Test func aRestartKeepsWhatWasTyped() throws {
            let file = URL(filePath: "/repo/a.swift")
            let old = try #require(model.chats[id])
            old.draft = "Half typed"
            old.attachments = [file]

            model.restartSessionNow(id)

            #expect(model.chats[id] == nil)
            let next = nextChat()
            #expect(next.draft == "Half typed")
            #expect(next.attachments == [file])
        }

        @Test func startingOverKeepsItToo() throws {
            try #require(model.chats[id]).draft = "Half typed"
            model.restartSessionNow(id, fresh: true)
            #expect(nextChat().draft == "Half typed")
        }

        @Test func aClosedTabKeepsItForWhenItComesBack() throws {
            try #require(model.chats[id]).draft = "Half typed"
            model.closeNow(try #require(model.workspace.allWorktrees.flatMap(\.panes).flatMap(\.tabs).first { $0.content.statusID == id }))
            #expect(model.workspace.session(id: id) == nil)
            #expect(nextChat().draft == "Half typed")
        }

        /// `launchChat` would need an agent to start here.
        private func nextChat() -> ChatSession {
            let chat = ChatSession.preview(.empty)
            model.show(chat, for: id)
            return chat
        }
    }
}
