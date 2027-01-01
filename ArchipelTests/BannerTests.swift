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

        /// With the setting on, a banner waits for the screen sharing check. The second one is posted
        /// right as the first one's check ends.
        @Test func onlyTheNewestOfTwoBannersGoesOut() async throws {
            let hasStarted = DispatchSemaphore(value: 0), mayAnswer = DispatchSemaphore(value: 0)
            model.settings.holdsNotificationsWhileSharingScreen = true
            model.screenSharing = ScreenSharingState {
                hasStarted.signal()
                mayAnswer.wait()
                return false
            }
            try post("Run a")
            try await waitUntil("the look has started") { hasStarted.wait(timeout: .now()) == .success }
            mayAnswer.signal()
            try post("Run b", after: 0.05)
            // In case there is a second check.
            mayAnswer.signal()

            try await waitUntil("a banner goes out") { model.notifier.tokens[id] != nil }
            #expect(model.notifier.tokens[id]?.request?.summary == "Run b")
            #expect(model.notifier.held.isEmpty)
        }

        /// `delay` blocks the main thread, so a banner already on its way is queued ahead of this one.
        private func post(_ summary: String, after delay: TimeInterval = 0) throws {
            Thread.sleep(forTimeInterval: delay)
            var activity = model.activity(for: id)
            activity.apply(.attentionRequested(.permission, message: summary, request: summary), isBeingViewed: false)
            model.postBanner(subject: try #require(model.attentionSubject(id)), activity: activity, title: "Claude", subtitle: "Work")
        }

        @Test func aBannerIsHeldWhileTheScreenIsShared() async throws {
            model.settings.holdsNotificationsWhileSharingScreen = true
            model.screenSharing = ScreenSharingState { nil }
            model.apply(.turnFinished(message: "Done."), to: id)
            try await waitUntil("the banner is held") { !model.notifier.held.isEmpty }
            #expect(model.notifier.tokens[id] == nil)
            model.notifier.holdWatch?.cancel()
        }
    }
}
