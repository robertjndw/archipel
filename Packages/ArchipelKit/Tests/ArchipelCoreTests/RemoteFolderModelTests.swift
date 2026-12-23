import Foundation
import RemoteFolderKit
import Testing
import TestSupport
@testable import ArchipelCore

struct RemoteFolderModelTests {
    let decoy: RemoteDecoy

    init() throws { decoy = try RemoteDecoy() }

    private func remote(_ path: String) throws -> URL {
        let machine = try #require(RemotePath(decoy.remote)).machine
        return try #require(RemotePath(machine: machine, absolutePath: path)).url(isDirectory: true)
    }

    private func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    private func version(_ key: String, in file: URL) throws -> Int {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        return try #require(object?[key] as? Int)
    }

    // MARK: Missing is not gone

    /// Deleting from the archive forgets the entry when its repository is not found.
    @Test func aRemoteFolderIsNotReportedAsAbsent() throws {
        #expect(try WorktreeLocation.folderExists(decoy.local))
        #expect(try !WorktreeLocation.folderExists(decoy.local.appending(path: "nowhere")))
        #expect(throws: RemoteFolderError()) { try WorktreeLocation.folderExists(decoy.remote) }
    }

    @Test func aRemoteWorktreeIsNeverProvablyGone() {
        let key = Project.worktreeKey(decoy.remote)
        // Only the folder itself is missing, which is what a deleted one looks like.
        #expect(!WorktreeLocation.isProvablyGone(decoy.remote) { $0 != key })
        #expect(WorktreeLocation.isProvablyGone(decoy.local) { $0 != Project.worktreeKey(decoy.local) })
    }

    /// The same places on this Mac hold what each of these looks for.
    @Test func nothingIsReadHereAboutARemoteWorktree() throws {
        let files = FileManager.default
        let registration = decoy.local.appending(path: "repo/.git/worktrees/tree")
        try files.createDirectory(at: registration, withIntermediateDirectories: true)
        for name in ["old", "new"] { try files.createDirectory(at: decoy.local.appending(path: name), withIntermediateDirectories: true) }
        try Data("gitdir: \(registration.path)\n".utf8).write(to: decoy.local.appending(path: "new/.git"))
        try Data("\(decoy.local.path)/old/.git\n".utf8).write(to: registration.appending(path: "gitdir"))
        #expect(WorktreeLocation.movedWorktree(from: decoy.local.appending(path: "old")) != nil)
        #expect(WorktreeLocation.recordedFolder(ofWorktreeAt: decoy.local.appending(path: "new")) != nil)
        #expect(WorktreeLocation.registeredWorktreeFolders(ofRepositoryAt: decoy.local.appending(path: "repo")).count == 1)
        #expect(WorktreeLocation.movedWorktree(from: decoy.remote.appending(path: "old")) == nil)
        #expect(WorktreeLocation.recordedFolder(ofWorktreeAt: decoy.remote.appending(path: "new")) == nil)
        #expect(WorktreeLocation.registeredWorktreeFolders(ofRepositoryAt: decoy.remote.appending(path: "repo")).isEmpty)
    }

    // MARK: New worktrees

    @Test func worktreesGoBelowTheHomeFolderOfTheMachine() throws {
        let root = WorktreeLocation.machineRoot(home: try remote("/home/me"))
        #expect(RemotePath(root)?.absolutePath == "/home/me/.archipel/worktrees")
        var project = Project(name: "My/App", folderURL: try remote("/home/me/code/app"))
        #expect(try WorktreeLocation.path(for: project, branch: "feature/x", defaultRoot: root) == remote("/home/me/.archipel/worktrees/My-App/feature-x"))
        // A folder of this Mac says nothing about the machine.
        project.worktreesDirectory = decoy.local
        #expect(try WorktreeLocation.path(for: project, branch: "x", defaultRoot: root) == remote("/home/me/.archipel/worktrees/My-App/x"))
        project.worktreesDirectory = try remote("/data/trees")
        #expect(try WorktreeLocation.path(for: project, branch: "x", defaultRoot: root) == remote("/data/trees/x"))
    }

    @Test func aTakenProjectFolderOnTheMachineIsAvoided() throws {
        let root = WorktreeLocation.machineRoot(home: try remote("/home/me"))
        func project(_ folder: URL, tree: URL?) -> Project {
            Project(name: "app", folderURL: folder, worktrees: tree.map { [Worktree(path: $0)] } ?? [])
        }
        let new = project(try remote("/home/me/b/app"), tree: nil)
        let other = project(try remote("/home/me/a/app"), tree: root.appending(path: "app/x", directoryHint: .isDirectory))
        // The same name at the same path, but here.
        let local = project(URL(filePath: "/x/app"), tree: URL(filePath: "/home/me/.archipel/worktrees/app/x"))
        #expect(WorktreeLocation.parentFolder(for: new, defaultRoot: root, among: [new, local]) == root.appending(path: "app", directoryHint: .isDirectory))
        #expect(WorktreeLocation.parentFolder(for: new, defaultRoot: root, among: [new, other]) == root.appending(path: "app-2", directoryHint: .isDirectory))
        #expect(WorktreeLocation.parentFolder(for: other, defaultRoot: root, among: [new, other]) == root.appending(path: "app", directoryHint: .isDirectory))
    }

    @Test func keysTellMachinesApart() throws {
        let other = try #require(RemotePath(machine: UUID(), absolutePath: decoy.local.path)).url(isDirectory: true)
        #expect(Set([decoy.local, decoy.remote, other].map(Project.worktreeKey)).count == 3)
        #expect(!WorktreeLocation.isSameFolder(decoy.local, decoy.remote))
        #expect(!WorktreeLocation.isSameFolder(other, decoy.remote))
    }

    @Test func clonesAreNotSuggestedBesideRemoteProjects() throws {
        let island = Island(
            name: "A",
            projects: [Project(name: "r", folderURL: try remote("/home/me/code/r")), Project(name: "l", folderURL: URL(filePath: "/Users/me/Work/l"))],
            cloneDirectory: try remote("/home/me/code")
        )
        let suggested = CloneLocation.suggestedParent(
            for: island, in: Workspace(islands: [island]), worktreesRoot: URL(filePath: "/Users/me/.archipel"), home: URL(filePath: "/Users/me")
        )
        #expect(suggested.path == "/Users/me/Work")
    }

    // MARK: Files

    /// Written by the last build that knew nothing of remote folders.
    @Test(arguments: [3, 4, 5])
    func localWorkspacesAreWrittenAsBefore(_ schema: Int) throws {
        let before = try fixture("workspace-\(schema)")
        let store = WorkspaceStore(fileURL: decoy.local.appending(path: "workspace.json"))
        try before.write(to: store.fileURL)
        #expect(try version("schemaVersion", in: store.fileURL) == schema)
        let workspace = try store.load()
        #expect(!workspace.hasRemoteFolder)
        try store.save(workspace)
        #expect(try Data(contentsOf: store.fileURL) == before)
    }

    @Test func localRunsAreWrittenAsBefore() throws {
        let before = try fixture("run-1")
        let store = RunStore(root: decoy.local)
        let object = try JSONSerialization.jsonObject(with: before) as? [String: Any]
        let id = try #require(UUID(uuidString: object?["id"] as? String ?? ""))
        let file = store.directory(for: id).appending(path: "run.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try before.write(to: file)
        try store.save(store.load(id))
        #expect(try Data(contentsOf: file) == before)
    }

    @Test(arguments: RemotePlace.allCases)
    func aRemoteFolderAnywhereRaisesTheVersion(_ place: RemotePlace) throws {
        let store = WorkspaceStore(fileURL: decoy.local.appending(path: "workspace.json"))
        let workspace = place.workspace(with: try remote("/home/me/repo"))
        #expect(workspace.schemaVersion == Workspace.baseSchemaVersion)
        try store.save(workspace)
        #expect(try version("schemaVersion", in: store.fileURL) == 6)
        #expect(try store.load() == workspace)
    }

    @Test func theVersionFallsBackOnceTheRemoteProjectIsGone() throws {
        let store = WorkspaceStore(fileURL: decoy.local.appending(path: "workspace.json"))
        var workspace = RemotePlace.folder.workspace(with: try remote("/home/me/repo"))
        try store.save(workspace)
        workspace = try store.load()
        workspace.removeProject(id: workspace.islands[0].projects[0].id)
        try store.save(workspace)
        #expect(try version("schemaVersion", in: store.fileURL) == 3)
    }

    @Test func onlyARemoteRunGetsTheNewFormat() throws {
        let store = RunStore(root: decoy.local)
        for (root, format) in [(decoy.remote, 2), (decoy.local, 1)] {
            let run = OrchestratorRun(goal: "g", createdAt: Date(timeIntervalSince1970: 1_790_000_000), workspaceRoot: root)
            try store.save(run)
            #expect(try version("formatVersion", in: store.directory(for: run.id).appending(path: "run.json")) == format)
            #expect(try store.load(run.id) == run)
        }
    }
}

/// Everywhere a workspace file can hold the URL of a folder or file.
enum RemotePlace: CaseIterable {
    case folder, worktreesFolder, worktree, fileTab, dismissedWorktree, icon, cloneFolder
    case archivedWorktree, fileTabOfArchivedWorktree, archivedIsland, archivedWorktreeOfArchivedIsland

    func workspace(with remote: URL) -> Workspace {
        let local = URL(filePath: "/tmp/repo", directoryHint: .isDirectory)
        let when = Date(timeIntervalSince1970: 1_790_000_000)
        var project = Project(name: "p", folderURL: local, worktrees: [Worktree(path: local, isMain: true)])
        var tree = Worktree(path: self == .worktree || isArchivedWorktree ? remote : local.appending(path: "tree"))
        if self == .fileTab || self == .fileTabOfArchivedWorktree {
            tree = Worktree(path: local.appending(path: "tree"))
            let tab = Tab(content: .file(remote.appending(path: "a.swift")))
            tree.panes = [Pane(tabs: [tab], selectedTabID: tab.id)]
            tree.focusedPaneID = tree.panes[0].id
        }
        switch self {
        case .folder, .archivedIsland: project.folderURL = remote
        case .worktreesFolder: project.worktreesDirectory = remote
        case .worktree, .fileTab: project.worktrees.append(tree)
        case .dismissedWorktree: project.dismissedWorktreePaths = [Project.worktreeKey(remote)]
        case .icon: project.icon = .image(remote.appending(path: "icon.png"))
        case .cloneFolder: break
        case .archivedWorktree, .fileTabOfArchivedWorktree, .archivedWorktreeOfArchivedIsland:
            project.archivedWorktrees = [ArchivedWorktree(worktree: tree, index: 1, archivedAt: when)]
        }
        let island = Island(name: "A", projects: [project], cloneDirectory: self == .cloneFolder ? remote : nil)
        guard self == .archivedIsland || self == .archivedWorktreeOfArchivedIsland else { return Workspace(islands: [island]) }
        return Workspace(islands: [Island(name: "B")], archivedIslands: [ArchivedIsland(island: island, index: 0, archivedAt: when)])
    }

    private var isArchivedWorktree: Bool { self == .archivedWorktree || self == .archivedWorktreeOfArchivedIsland }
}

/// The app finds a program that went on without it by this id only.
@Test func aSessionKeepsTheIDOfItsRemoteProgram() throws {
    let session = Session(title: "Shell", agent: .shell, remoteID: "5c45302e", runsOnThisMac: true)
    let read = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
    #expect(read.remoteID == "5c45302e" && read.runsOnThisMac == true)
    let local = try JSONEncoder().encode(Session(title: "Shell", agent: .shell))
    #expect(!String(decoding: local, as: UTF8.self).contains("remoteID"))
    #expect(!String(decoding: local, as: UTF8.self).contains("runsOnThisMac"))
}
