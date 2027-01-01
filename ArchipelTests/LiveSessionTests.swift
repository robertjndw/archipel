import AgentKit
import ArchipelCore
import ChatUI
import Foundation
import Observation
import Synchronization
import Testing
@testable import Archipel

extension AppTests {
    struct LiveSessionTests {
        private let id = PreviewFixtures.claudeSessionID
        private let other = PreviewFixtures.reviewSessionID
        private let model = AppModel(preview: PreviewFixtures.workspace)

        @Test func aChangeReachesOnlyWhatShowsThatSession() {
            model.ensureLive(id)
            model.ensureLive(other)
            #expect(!notifies { model.chat(of: other) } when: { model.show(chat(), for: id) })
            #expect(!notifies { model.launchFailure(of: other) } when: { model.ensureLive(id).process.launchFailure = "No" })
            #expect(!notifies { model.context(of: other) } when: { model.recordContext(context(tokens: 1), for: id) })
            #expect(!notifies { model.runtimeAgent(of: other) } when: { model.updateRuntimeAgent(id) { $0.observe(claudeInFront) } })
            #expect(!notifies { model.chat(of: other) } when: { model.tearDown(id, restarting: true) })
        }

        @Test func aChangeReachesOnlyWhatShowsThatPart() {
            model.show(chat(), for: id)
            model.recordContext(context(tokens: 1), for: id)
            #expect(!notifies { model.chat(of: id) } when: { model.recordContext(context(tokens: 2), for: id) })
            #expect(!notifies { model.liveSessions } when: { model.ensureLive(id).process.launchFailure = "No" })
            #expect(notifies { model.context(of: id) } when: { model.recordContext(context(tokens: 3), for: id) })
        }

        @Test func goingOverAllSessionsFollowsOnePartOfThem() {
            model.show(chat(), for: id)
            model.ensureLive(other)
            #expect(!notifies { model.sessions(with: \.chat).count } when: { model.ensureLive(id).process.launchFailure = "No" })
            #expect(!notifies { model.sessions(with: \.chat).count } when: { model.recordContext(context(tokens: 1), for: other) })
            #expect(notifies { model.sessions(with: \.chat).count } when: { model.show(chat(), for: other) })
        }

        /// A pane is on screen before its session has started.
        @Test func aReaderHearsOfASessionThatHadNothingYet() {
            #expect(notifies { model.chat(of: id) } when: { model.show(chat(), for: id) })
            #expect(notifies { model.chat(of: id) } when: { model.tearDown(id, restarting: true) })
            #expect(notifies { model.chat(of: id) } when: { model.show(chat(), for: id) })
            #expect(notifies { model.chat(of: id) } when: { model.tearDown(id) })
            #expect(notifies { model.chat(of: id) } when: { model.show(chat(), for: id) })
        }

        @Test func readingMakesNothing() {
            #expect(model.chat(of: id) == nil)
            #expect(model.launchFailure(of: id) == nil)
            #expect(model.modelName(for: id) == nil)
            #expect(model.agentOverrides(in: PreviewFixtures.workspace.allWorktrees[0]).isEmpty)
            model.tearDown(id)
            #expect(model.liveSessions.isEmpty)
        }

        @Test func aRestartForgetsTheProcessAndKeepsTheRest() {
            let live = fill()
            let job = live.process.jobs[.progressCheck]

            model.tearDown(id, restarting: true)

            #expect(model.live(id) === live)
            #expect(job?.isCancelled == true)
            #expect(model.chat(of: id) == nil)
            #expect(model.launchFailure(of: id) == nil)
            #expect(model.remote(of: id) == nil)
            #expect(model.runtimeAgent(of: id) == nil)
            #expect(live.process.reportedModel == nil)
            #expect(live.process.launchedModel == nil)
            #expect(live.process.jobs.isEmpty)
            #expect(live.process.startedAt == nil)

            #expect(model.script(of: id) != nil)
            #expect(model.pendingReview(of: id) != nil)
            #expect(model.context(of: id) != nil)
            #expect(model.promptCache(of: id) != nil)
            #expect(live.launchGeneration == 3)
            #expect(live.initialPrompt == "Fix it")
        }

        @Test func closingForgetsEverything() {
            let live = fill()
            let job = live.process.jobs[.progressCheck]
            let read = live.promptCacheRead
            model.ensureLive(other).script = ScriptRun(kind: .setup, command: "make")

            model.tearDown(id)

            #expect(model.live(id) == nil)
            #expect(job?.isCancelled == true)
            #expect(read?.isCancelled == true)
            #expect(model.script(of: other) != nil)
            // Undoing the close waits for the old agent.
            #expect(model.stoppingChats[id] != nil)
        }

        @Test func aNewConversationHasNoContextYet() {
            model.recordContext(context(tokens: 1), for: id)
            model.restartSessionNow(id)
            #expect(model.context(of: id) != nil)
            model.ensureLive(id).promptCache = PromptCacheState(lastRequestAt: .now, ttl: 300)
            model.restartSessionNow(id, fresh: true)
            #expect(model.context(of: id) == nil)
            #expect(model.promptCache(of: id) == nil)
        }

        /// Its agent may still have the conversation open when the tab is closed and comes back.
        @Test func closingDoesNotForgetAChatThatIsBeingReplaced() async throws {
            model.show(chat(), for: id)
            model.tearDown(id, restarting: true)
            let stopping = try #require(model.stoppingChats[id])
            model.tearDown(id)
            #expect(model.stoppingChats[id] == stopping)
            await model.waitForStoppingChat(of: id)
            #expect(model.stoppingChats[id] == nil)
        }

        @Test func aChatThatHasStoppedIsForgottenByItself() async throws {
            model.show(chat(), for: id)
            model.tearDown(id, restarting: true)
            for _ in 0 ..< 1000 where model.stoppingChats[id] != nil { try await Task.sleep(for: .milliseconds(5)) }
            #expect(model.stoppingChats[id] == nil)
        }

        /// A launch waits for the login shell. In that time the tab can be closed and reopened.
        @Test func aLaunchFromBeforeACloseIsNotTheLatestAfterIt() {
            let launch = model.nextLaunch(of: id)
            model.tearDown(id)
            #expect(model.live(id)?.launchGeneration == nil)
            #expect(model.nextLaunch(of: id) != launch)
            #expect(model.nextLaunch(of: other) != model.live(id)?.launchGeneration)
        }

        private func fill() -> LiveSession {
            model.show(chat(), for: id)
            let live = model.ensureLive(id)
            live.process.launchFailure = "No"
            live.process.remote = RemoteSessionState(machine: UUID())
            live.process.runtimeAgent = RuntimeAgentState()
            live.process.reportedModel = "Opus"
            live.process.launchedModel = "opus"
            live.process.startedAt = .now
            live.process.jobs[.progressCheck] = Task { try? await Task.sleep(for: .seconds(60)) }
            live.script = ScriptRun(kind: .setup, command: "make")
            live.pendingReview = PendingReview(payload: .prompt("Go on", kind: .conflicts), requestedAt: .now)
            live.context = context(tokens: 1)
            live.promptCache = PromptCacheState(lastRequestAt: .now, ttl: 300)
            live.launchGeneration = 3
            live.initialPrompt = "Fix it"
            live.promptCacheRead = Task { try? await Task.sleep(for: .seconds(60)) }
            return live
        }

        private func chat() -> ChatSession { ChatSession(previewAgentName: "Claude", phase: .ready) }

        private func context(tokens: Int) -> SessionContext {
            SessionContext(usedTokens: tokens, windowSize: 200_000, usedPercent: 1, transcriptPath: nil, model: "Opus")
        }

        private let claudeInFront = ForegroundObservation(agent: .claude, process: nil, shellInForeground: false)

        /// Whether a view that shows `value` would be drawn again for `change`.
        private func notifies<Value>(_ value: () -> Value, when change: () -> Void) -> Bool {
            let flag = Flag()
            withObservationTracking { _ = value() } onChange: { flag.isUp.withLock { $0 = true } }
            change()
            return flag.isUp.withLock { $0 }
        }
    }
}

private nonisolated final class Flag: Sendable {
    let isUp = Mutex(false)
}
