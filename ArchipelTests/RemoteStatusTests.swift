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

        /// As the next launch of the app reads it.
        private var saved: RemoteMachineStore.LastSeen? {
            RemoteMachineStore(defaults: UserDefaults(suiteName: "ArchipelPreview")!).lastSeen(Self.remoteID)
        }
    }
}
