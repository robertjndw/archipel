import ArchipelCore
import ChatUI
import Foundation
import Testing
@testable import Archipel

extension AppTests {
    /// Each model on the folder is one run of the app.
    struct UnsentTextTests {
        private let id = PreviewFixtures.claudeSessionID
        private let folder = FileManager.default.temporaryDirectory.appending(path: "UnsentTextTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        private var file: URL { folder.appending(path: "unsent-prompts.json") }
        private let workspace: Workspace

        init() {
            var workspace = PreviewFixtures.workspace
            workspace.updateSession(id: id) { $0.interface = .acp }
            self.workspace = workspace
        }

        private func inFolder(_ test: () throws -> Void) throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try test()
        }

        private func launch(_ workspace: Workspace? = nil) -> AppModel { AppModel(preview: workspace ?? self.workspace, savingIn: folder) }

        /// `launchChat` would need an agent to start here.
        @discardableResult private func openChat(in model: AppModel) -> ChatSession {
            let chat = ChatSession(previewAgentName: "Claude", phase: .ready)
            model.show(chat, for: id)
            return chat
        }

        @Test func aQuitKeepsWhatWasTyped() throws {
            try inFolder {
                let first = launch()
                openChat(in: first).draft = "Half typed"
                first.shutDown()

                let chat = openChat(in: launch())
                #expect(chat.draft == "Half typed")
                #expect(!chat.isTurnRunning)
            }
        }

        @Test func itStaysWhileTheChatIsNotOpened() throws {
            try inFolder {
                let first = launch()
                openChat(in: first).draft = "Half typed"
                first.shutDown()
                launch().shutDown()
                #expect(openChat(in: launch()).draft == "Half typed")
            }
        }

        @Test func whatWasSentOrClearedDoesNotComeBack() throws {
            try inFolder {
                let first = launch()
                openChat(in: first).draft = "Half typed"
                first.shutDown()
                let second = launch()
                openChat(in: second).draft = ""
                second.shutDown()
                #expect(!FileManager.default.fileExists(atPath: file.path))
                #expect(openChat(in: launch()).draft.isEmpty)
            }
        }

        /// A quit that is cancelled only took the app out of the front.
        @Test func savingLeavesItInTheChat() throws {
            try inFolder {
                let model = launch()
                let chat = openChat(in: model)
                chat.draft = "Half typed"
                model.saveUnsentText()
                #expect(model.saveUnsentTextNow())
                #expect(chat.draft == "Half typed")
                #expect(FileManager.default.fileExists(atPath: file.path))
            }
        }

        @Test func aSessionInATerminalKeepsItForLater() throws {
            try inFolder {
                let first = launch()
                openChat(in: first).draft = "Half typed"
                first.tearDown(id, restarting: true)
                first.shutDown()
                #expect(openChat(in: launch()).draft == "Half typed")
            }
        }

        @Test func aClosedTabsTextGoes() throws {
            try inFolder {
                let model = launch()
                openChat(in: model).draft = "Half typed"
                model.closeNow(try #require(model.workspace.allWorktrees.flatMap(\.panes).flatMap(\.tabs).first { $0.content.statusID == id }))
                model.shutDown()
                #expect(!FileManager.default.fileExists(atPath: file.path))
            }
        }

        @Test func anArchivedWorktreeKeepsIt() throws {
            try inFolder {
                let model = launch()
                openChat(in: model).draft = "Half typed"
                let island = try #require(model.workspace.islands.first { $0.projects.flatMap(\.worktrees).flatMap(\.sessions).contains { $0.id == id } })
                model.changingSelection { $0.archiveIsland(id: island.id) }
                try #require(model.workspace.session(id: id) == nil)
                model.shutDown()
                #expect(openChat(in: launch(model.workspace)).draft == "Half typed")
            }
        }

        @Test func aWorkspaceSetAsideKeepsItsText() throws {
            try inFolder {
                let first = launch()
                openChat(in: first).draft = "Half typed"
                first.shutDown()
                let before = try Data(contentsOf: file)
                let aside = folder.appending(path: "workspace.corrupt-\(Int(Date().timeIntervalSince1970 * 1000)).json")
                try Data().write(to: aside)
                launch(Workspace()).shutDown()
                try #expect(Data(contentsOf: file) == before)
                #expect(openChat(in: launch()).draft == "Half typed")
            }
        }

        @Test func aGoalComesBackUntilItIsSent() throws {
            try inFolder {
                let first = launch()
                first.newOrchestratorRun()
                let run = try #require(first.orchestrator.entries.keys.first)
                first.orchestrator.entry(for: run)?.viewState.goalDraft = "Build it"
                first.shutDown()

                let second = launch(first.workspace)
                second.loadOrchestratorRuns()
                let entry = try #require(second.orchestrator.entry(for: run))
                #expect(entry.viewState.goalDraft == "Build it")
                #expect(entry.engine.run.goal.isEmpty)
                entry.engine.submitGoal("Build it")
                second.shutDown()
                #expect(!FileManager.default.fileExists(atPath: file.path))
            }
        }
    }
}
