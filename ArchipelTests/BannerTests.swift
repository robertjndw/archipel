import ArchipelCore
import Foundation
import Testing
@testable import Archipel

extension AppTests {
    struct BannerTests {
        private let id = Session.ID()
        private let model: AppModel

        init() {
            let project = Project(name: "App", folderURL: URL(filePath: "/repo"), worktrees: [
                Worktree(path: URL(filePath: "/repo"), branch: "main", isMain: true, sessions: [
                    Session(title: "Terminal", agent: .shell), Session(id: id, title: "Claude", agent: .claude),
                ]),
            ])
            model = AppModel(preview: Workspace(islands: [Island(name: "Work", symbol: "briefcase", tint: .blue, projects: [project])]))
            model.settings.holdsNotificationsWhileSharingScreen = false
            for event in [AgentEvent.launched, .sessionStarted, .promptSubmitted] { model.apply(event, to: id) }
        }

        @Test func aResultWaitsForTheCommandItLeftRunning() throws {
            let task = BackgroundTask(id: "build", kind: .command)
            model.apply(.turnFinished(message: "Building.", tasks: [task]), to: id)
            #expect(model.notifier.tokens[id] == nil)
            #expect(model.activity(for: id).isUnfinished)

            model.apply(.backgroundTasksEnded([task.id]), to: id)

            let token = try #require(model.notifier.tokens[id]?.token)
            #expect(model.activity(for: id).status == .finished)
            model.apply(.backgroundTasksEnded([task.id]), to: id)
            #expect(model.notifier.tokens[id]?.token == token, "It is announced once")
        }

        @Test func theNextTurnOutdatesTheBanner() {
            model.apply(.turnFinished(message: "Done."), to: id)
            #expect(model.notifier.tokens[id] != nil)
            model.apply(.promptSubmitted, to: id)
            #expect(model.notifier.tokens[id] == nil)
        }
    }
}
