#if DEBUG
import AgentKit
import ArchipelCore
import Foundation
import RemoteFolderKit
import RemoteKit

/// A pretended machine for previews. No ssh and no file is involved.
enum RemotePreview {
    static let studioID = UUID(uuidString: "00000000-0000-0000-0000-0000000E0001")!
    static let labID = UUID(uuidString: "00000000-0000-0000-0000-0000000E0002")!

    static func connection(name: String = "studio", _ phase: RemoteMachine.Phase) -> MachineConnection {
        MachineConnection(Machine(id: studioID, name: name, destination: SSHDestination("alex@studio.local")!), preview: phase)
    }

    static func registerRunner(deniesAll: Bool = false) {
        RemoteCommandRunners.register(Runner(deniesAll: deniesAll), for: studioID)
        RemoteHomes.shared.set(folder("/home/alex"))
    }

    static func folder(_ path: String, on machine: UUID = studioID) -> URL {
        RemotePath(machine: machine, absolutePath: path)!.url(isDirectory: true)
    }

    /// Answers what `RemoteFolderListing` asks, in its format: fields that end in a zero.
    private struct Runner: RemoteCommandRunner {
        var deniesAll = false

        func run(_ command: RemoteCommand, onStdout _: (@Sendable @concurrent (Data) async throws -> Void)?) async throws -> RemoteCommandOutput {
            guard command.argv.count > 5 else { throw RemoteCommandError.unexpectedAnswer }
            let path = command.argv[5].isEmpty ? "/home/alex" : command.argv[5]
            var fields: [String]
            switch path {
            case _ where deniesAll: fields = ["denied"]
            case "~/x": fields = ["missing"]
            case "/home/alex/empty": fields = ["ok", "-\(path)\n", "end"]
            case let path where path.contains("Kunden"):
                fields = ["ok", "-\(path)\n"] + (1...30).map { "-Jahresabschlussunterlagen und Verfahrensdokumentation der Abteilung Softwareentwicklung \($0)" }
            default:
                fields = ["ok", "-\(path)\n"] + [
                    "rarchipel-notes", "rblog", "-Downloads", "rdotfiles", "-experiments", "rinfra", "rorbit", "-orbit-worktrees", "-Pictures", "rtokens", "-.cache",
                ] + ["end"]
            }
            fields = command.argv[4] == "list" ? fields : Array(fields.prefix(2))
            return RemoteCommandOutput(status: 0, stdout: Data(fields.map { $0 + "\0" }.joined().utf8), stderr: Data())
        }
    }
}

extension AppModel {
    /// Two projects on other machines: Orbit's is connected, Blog's is not. In each a Claude was working.
    static func remotePreview() -> AppModel {
        RemoteHomes.shared.set(RemotePreview.folder("/home/alex"))
        var activities: [Session.ID: SessionActivity] = [:]
        func project(_ name: String, on machine: UUID, branches: [String]) -> Project {
            let folder = RemotePreview.folder("/home/alex/code/\(name.lowercased())", on: machine)
            let worktrees = branches.enumerated().map { index, branch in
                let session = Session(title: "Claude Code", agent: .claude)
                if index > 0 {
                    activities[session.id] = SessionActivity(status: .working)
                    activities[session.id]?.isOutOfTouch = machine == RemotePreview.labID
                }
                return Worktree(
                    path: index == 0 ? folder : RemotePreview.folder("/home/alex/.archipel/worktrees/\(name)/\(WorktreeLocation.folderName(forBranch: branch))", on: machine),
                    branch: branch, isMain: index == 0, sessions: index == 0 ? [] : [session]
                )
            }
            return Project(name: name, folderURL: folder, worktrees: worktrees)
        }
        let projects = [
            project("Orbit", on: RemotePreview.studioID, branches: ["main", "feat/offline-mode"]),
            project("Blog", on: RemotePreview.labID, branches: ["main", "fix/typos"]),
        ]
        let model = AppModel(preview: Workspace(islands: [Island(name: "Work", projects: projects)]), activities: activities)
        model.settings.remoteMachinesEnabled = true
        model.settings.worktreeBoundariesEnabled = true
        model.remoteMachines = RemoteMachineStore(preview: [
            RemotePreview.connection(.connected(.preview())),
            MachineConnection(Machine(id: RemotePreview.labID, name: "lab", destination: SSHDestination("lab")!), preview: .failed(.needsAnswer)),
        ])
        for window in model.windowModels {
            window.machinePresence.update(
                [RemotePreview.studioID: .connected(.preview()), RemotePreview.labID: .failed(.needsAnswer)]
            )
        }
        return model
    }
}
#endif
