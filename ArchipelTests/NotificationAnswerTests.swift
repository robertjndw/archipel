import ACPKit
import ArchipelCore
import ChatUI
import Foundation
import Testing
@testable import Archipel

extension AppTests {
    /// Buttons of a notification about a chat that isn't on screen.
    struct NotificationAnswerTests {
        private let id = Session.ID()
        private let model: AppModel

        init() {
            let project = Project(name: "App", folderURL: URL(filePath: "/repo"), worktrees: [
                Worktree(path: URL(filePath: "/repo"), branch: "main", isMain: true, sessions: [
                    Session(title: "Terminal", agent: .shell), Session(id: id, title: "Claude", agent: .claude, interface: .acp),
                ]),
            ])
            model = AppModel(preview: Workspace(islands: [Island(name: "Work", symbol: "briefcase", tint: .blue, projects: [project])]))
            // Whoever runs the tests may be sharing their screen.
            model.settings.holdsNotificationsWhileSharingScreen = false
        }

        @Test func allowAnswersTheRequestTheNotificationShows() async throws {
            let chat = chat(asking: [1])
            ask(1)

            try model.answer(response(.allow))

            try await waitUntil("the request is answered") { chat.permissionRequests.isEmpty }
            #expect(model.activity(for: id).status == .working)
            #expect(selected != id)
            #expect(model.notifier.tokens[id] == nil)
        }

        @Test func allowOnAnOlderNotificationAnswersNothing() async throws {
            let chat = chat(asking: [2])
            ask(1)
            let old = try response(.allow)
            model.receive(.agent(.attentionSettled), for: id)
            ask(2)

            model.answer(old)

            #expect(selected == id)
            try await expectUntouched(chat, [2])
        }

        /// The Live Activity's buttons come with the request they were drawn for, and no token.
        @Test func allowForARequestThatWasReplacedAnswersNothing() async throws {
            let chat = chat(asking: [2])
            ask(1)
            let shown = try #require(model.activity(for: id).pendingRequest)
            model.receive(.agent(.attentionSettled), for: id)
            ask(2)

            try model.answer(response(.allow), about: shown)

            #expect(selected == id)
            try await expectUntouched(chat, [2])
        }

        @Test func allowLeavesTheOtherRequestsOfTheChatAlone() async throws {
            let chat = chat(asking: [1, 2])
            ask(1)

            try model.answer(response(.allow))

            try await waitUntil("a request is answered") { chat.permissionRequests.count < 2 }
            #expect(chat.permissionRequests.map(\.id) == [.int(2)])
        }

        @Test func aReplyThatCannotBeSentWaitsInTheComposer() throws {
            let chat = chat(asking: [])
            model.receive(.agent(.promptSubmitted), for: id)
            model.receive(.agent(.turnFinished(message: "Done.")), for: id)

            try model.answer(response(.reply("Now the tests")))

            #expect(chat.draft == "Now the tests")
            #expect(selected == id)
        }

        // MARK: Helpers

        private var selected: Session.ID? { model.activeWindow.focusedTab?.content.statusID }

        private func chat(asking requests: [Int]) -> ChatSession {
            let options = [
                PermissionOption(optionId: "allow", name: "Allow", kind: .allowOnce), PermissionOption(optionId: "reject", name: "Reject", kind: .rejectOnce),
            ]
            let chat = ChatSession(previewAgentName: "Claude", phase: .ready, permissionRequests: requests.map {
                let call = "call-\($0)"
                return ChatPermissionRequest(id: .int($0), options: options, toolCall: ToolCall(toolCallId: call, title: call), requestedToolCall: ToolCallUpdate(toolCallId: call))
            }, isTurnRunning: !requests.isEmpty)
            model.ensureLive(id).process.chat = chat
            model.receive(.agent(.sessionStarted), for: id)
            return chat
        }

        private func ask(_ request: Int) {
            model.receive(.agent(.attentionRequested(.permission, message: "Run \(request)", request: String(request))), for: id)
        }

        /// What a button of the session's newest notification sends.
        private func response(_ choice: AttentionNotifier.Response.Choice) throws -> AttentionNotifier.Response {
            let token = try #require(model.notifier.tokens[id]?.token, "There is no notification")
            return .init(sessionID: id, choice: choice, status: AttentionNotifier.statusKey(model.activity(for: id).status), token: token)
        }

        private func expectUntouched(_ chat: ChatSession, _ requests: [Int]) async throws {
            // An answer is given in a task of its own.
            for _ in 0..<20 { await Task.yield() }
            #expect(chat.permissionRequests.map(\.id) == requests.map { .int($0) })
            #expect(model.activity(for: id).status == .needsAttention(.permission))
        }
    }
}
