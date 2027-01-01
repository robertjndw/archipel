import ArchipelCore
import Foundation
import RemoteFolderKit
import RemoteKit
import Testing
@testable import Archipel

extension AppTests {
    /// What is kept of a session on another machine, for the next time it is connected to.
    struct RemoteStatusTests {
        private let id = Session.ID()
        private let model: AppModel
        private static let remoteID = "session-there"

        init() {
            let machine = Machine(name: "studio", destination: SSHDestination("me@studio.example")!)
            let folder = RemotePath(machine: machine.id, absolutePath: "/home/me/app")!.url(isDirectory: true)
            let project = Project(name: "App", folderURL: folder, worktrees: [
                Worktree(path: folder, branch: "main", isMain: true, sessions: [Session(id: id, title: "Claude", agent: .claude, remoteID: Self.remoteID)]),
            ])
            model = AppModel(preview: Workspace(islands: [Island(name: "Work", symbol: "briefcase", tint: .blue, projects: [project])]))
            model.ensureLive(id).process.remote = RemoteSessionState(machine: machine.id, stage: .shown)
            for event in [AgentEvent.launched, .sessionStarted, .promptSubmitted] { model.apply(event, to: id) }
        }

        @Test func anAnswerIsSaved() {
            model.apply(.attentionRequested(.permission, message: "Run it?"), to: id)
            #expect(saved?.asks == .permission)

            // What a notification's button does. No report from the machine follows it.
            model.resolveAttention(of: id, to: .working)
            #expect(saved?.asks == nil)
            #expect(saved?.isWorking == true)

            model.apply(.turnFinished(message: "Done."), to: id)
            #expect(saved == nil)
        }

        @Test func aDenialThatEndsTheTurnIsSaved() {
            model.apply(.attentionRequested(.permission, message: "Run it?"), to: id)
            model.resolveAttention(of: id, to: .finished)
            #expect(saved == nil)
        }

        /// The key would only arrive once the machine is back, and someone else may have answered by then.
        @Test func aRequestCannotBeAnsweredWhileTheMachineIsAway() throws {
            model.apply(.attentionRequested(.permission, message: "Bash: ls"), to: id)
            let session = try #require(model.workspace.session(id: id))
            var activity = model.activity(for: id)
            activity.isOutOfTouch = false
            #expect(model.notificationCategory(for: session, activity: activity) == .permission)
            activity.isOutOfTouch = true
            #expect(model.notificationCategory(for: session, activity: activity) == nil)

            let request = activity.pendingRequest
            let press = AttentionNotifier.Response(sessionID: id, choice: .allow, status: AttentionNotifier.statusKey(activity.status), token: "")
            model.answer(press, about: request)
            #expect(model.activity(for: id).pendingRequest == request)
        }

        /// A machine with projects gets its old id when it is added again.
        @Test func whatHasToEndIsKeptForAMachineThatWasRemoved() throws {
            let name = "ArchipelRemovedMachine"
            let defaults = try #require(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let machine = Machine(name: "studio", destination: SSHDestination("me@studio.example")!)
            defaults.set(try JSONEncoder().encode([machine]), forKey: "settings.remoteMachines")
            let store = RemoteMachineStore(defaults: defaults)
            store.isInUse = { _ in true }
            store.endSession("before", on: machine.id)
            store.remove(machine.id)
            store.endSession("after", on: machine.id)
            #expect(RemoteMachineStore(defaults: defaults).isEnding("before") && RemoteMachineStore(defaults: defaults).isEnding("after"))

            store.isInUse = { _ in false }
            store.endSession("nowhere", on: machine.id)
            #expect(!store.isEnding("nowhere"))
        }

        /// As the next launch of the app reads it.
        private var saved: RemoteMachineStore.LastSeen? {
            RemoteMachineStore(defaults: UserDefaults(suiteName: "ArchipelPreview")!).lastSeen(Self.remoteID)
        }
    }
}
