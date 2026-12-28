import ArchipelCore
import ControlKit
import Foundation
import RemoteFolderKit
import Testing

@Suite struct ControlResolverTests {
    private func worktree(_ path: String, branch: String? = nil, isMain: Bool = false) -> Worktree {
        Worktree(path: URL(fileURLWithPath: path), branch: branch, isMain: isMain)
    }

    private func project(_ name: String, at path: String, worktrees: [Worktree]) -> Project {
        Project(name: name, folderURL: URL(fileURLWithPath: path), worktrees: worktrees)
    }

    private func workspace(_ projects: [Project], secondIsland: [Project] = []) -> Workspace {
        var ws = Workspace(islands: [Island(name: "one", projects: projects)] + (secondIsland.isEmpty ? [] : [Island(name: "two", projects: secondIsland)]))
        ws.selectedIslandID = ws.islands[0].id
        return ws
    }

    private func resolver(_ ws: Workspace, in directory: String = "/nowhere") -> ControlResolver {
        ControlResolver(workspace: ws, workingDirectory: directory)
    }

    private func failure<T>(_ body: () throws(ControlError) -> T) -> ControlError? {
        do { _ = try body() } catch { return error }
        return nil
    }

    // MARK: Other machines

    @Test func whatIsOnAnotherMachineIsNamedByItsID() throws {
        let folder = try #require(RemotePath(machine: UUID(), absolutePath: "/home/me/repo")).url(isDirectory: true)
        let main = Worktree(path: folder, branch: "main", isMain: true)
        let remote = Project(name: "repo", folderURL: folder, worktrees: [main])
        let ws = workspace([remote, project("repo", at: "/work/repo", worktrees: [worktree("/work/repo", branch: "main", isMain: true)])])
        #expect(failure { () throws(ControlError) in try resolver(ws).worktree("main") }?.candidates == [main.id.uuidString, "/work/repo"].sorted())
        #expect(failure { () throws(ControlError) in try resolver(ws).project("repo") }?.candidates == [remote.id.uuidString, "/work/repo"].sorted())
        // The same path here would be another folder, which may be about to be removed.
        #expect(failure { () throws(ControlError) in try resolver(ws).worktree("/home/me/repo") }?.candidates.contains(main.id.uuidString) == true)
        #expect(try resolver(ws).worktree(main.id.uuidString).id == main.id)
    }

    /// The sandbox of a bounded session ends at this Mac.
    @Test func aBoundedSessionCantHaveAnythingStartedOnAnotherMachine() throws {
        let folder = try #require(RemotePath(machine: UUID(), absolutePath: "/home/me/repo")).url(isDirectory: true)
        let there = Worktree(path: folder, branch: "main", isMain: true)
        let remote = Project(name: "repo", folderURL: folder, worktrees: [there])
        let here = worktree("/work/app", branch: "main", isMain: true)
        let resolver = resolver(workspace([remote, project("app", at: "/work/app", worktrees: [here])]), in: "/work/app")
        func refuses(_ command: ControlCommand) -> Bool { resolver.refusal(ofBounded: command) != nil }

        #expect(refuses(.startSession(.init(worktree: there.id.uuidString))))
        #expect(refuses(.createWorktree(.init(project: remote.id.uuidString, branch: "x"))))
        #expect(refuses(.createWorktree(.init(project: "repo", agent: .init(agent: "codex")))))
        #expect(refuses(.removeWorktree(.init(worktree: "main"))))
        #expect(!refuses(.startSession(.init())))
        #expect(!refuses(.startSession(.init(worktree: here.id.uuidString))))
        #expect(!refuses(.createWorktree(.init(branch: "x", agent: .init()))))
        // For the command itself to report.
        #expect(!refuses(.startSession(.init(worktree: "nope"))))
        #expect(!refuses(.listWorktrees(.init(all: true))))
    }

    // MARK: Current worktree

    @Test func theCurrentWorktreeHoldsTheWorkingDirectory() throws {
        let main = worktree("/work/app", branch: "main", isMain: true), feat = worktree("/work/app-feat", branch: "feat")
        let ws = workspace([project("app", at: "/work/app", worktrees: [main, feat])])
        #expect(resolver(ws, in: "/work/app-feat/Sources/deep").currentWorktree?.id == feat.id)
        #expect(resolver(ws, in: "/work/app").currentWorktree?.id == main.id)
        #expect(resolver(ws, in: "/work/app/").currentWorktree?.id == main.id)
    }

    @Test func aSiblingWithTheSamePrefixIsNotHeld() {
        let main = worktree("/work/app", isMain: true)
        let ws = workspace([project("app", at: "/work/app", worktrees: [main])])
        #expect(resolver(ws, in: "/work/application").currentWorktree == nil)
        #expect(resolver(ws, in: "/work").currentWorktree == nil)
    }

    @Test func theDeepestNestedWorktreeWins() {
        let main = worktree("/work/app", isMain: true), nested = worktree("/work/app/.wt/feat", branch: "feat")
        let deeper = worktree("/work/app/.wt/feat/inner", branch: "inner")
        let ws = workspace([project("app", at: "/work/app", worktrees: [main, nested, deeper])])
        #expect(resolver(ws, in: "/work/app/src").currentWorktree?.id == main.id)
        #expect(resolver(ws, in: "/work/app/.wt/feat/src").currentWorktree?.id == nested.id)
        #expect(resolver(ws, in: "/work/app/.wt/feat/inner/x").currentWorktree?.id == deeper.id)
    }

    @Test func aTrailingSlashOnTheTrackedPathDoesNotMatter() {
        let main = Worktree(path: URL(fileURLWithPath: "/work/app/", isDirectory: true), isMain: true)
        let ws = workspace([project("app", at: "/work/app", worktrees: [main])])
        #expect(resolver(ws, in: "/work/app/x").currentWorktree?.id == main.id)
    }

    @Test func symlinkedTmpMatchesItsRealPath() throws {
        let real = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "resolver-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: real.appending(path: "sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: real) }
        let link = real.deletingLastPathComponent().appending(path: "link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        defer { try? FileManager.default.removeItem(at: link) }

        let main = Worktree(path: link, isMain: true)
        let ws = workspace([Project(name: "app", folderURL: link, worktrees: [main])])
        #expect(resolver(ws, in: real.appending(path: "sub").path).currentWorktree?.id == main.id)
        #expect(try resolver(ws).worktree(real.path).id == main.id)
    }

    @Test func tmpAndPrivateTmpAreTheSameFolder() throws {
        guard FileManager.default.fileExists(atPath: "/private/tmp") else { return }
        let main = worktree("/tmp/resolver-app", isMain: true)
        let ws = workspace([project("app", at: "/tmp/resolver-app", worktrees: [main])])
        #expect(resolver(ws, in: "/private/tmp/resolver-app/src").currentWorktree?.id == main.id)
        #expect(try resolver(ws).worktree("/private/tmp/resolver-app").id == main.id)

        let recordedReal = worktree("/private/tmp/resolver-real", isMain: true)
        let ws2 = workspace([project("real", at: "/private/tmp/resolver-real", worktrees: [recordedReal])])
        #expect(resolver(ws2, in: "/tmp/resolver-real").currentWorktree?.id == recordedReal.id)
    }

    @Test func removingTheCallersOwnWorktreeIsRecognised() {
        let main = worktree("/work/app", isMain: true), feat = worktree("/work/app-feat", branch: "feat")
        let nested = worktree("/work/app/.wt/n", branch: "n")
        let ws = workspace([project("app", at: "/work/app", worktrees: [main, feat, nested])])
        let r = resolver(ws, in: "/work/app/.wt/n/src")
        #expect(r.isCurrent(nested))
        #expect(r.isCurrent(main))
        #expect(!r.isCurrent(feat))
        #expect(!resolver(ws, in: "/elsewhere").isCurrent(main))
    }

    // MARK: Nil selectors

    @Test func noSelectorMeansTheCurrentOne() throws {
        let main = worktree("/work/app", isMain: true), feat = worktree("/work/app-feat", branch: "feat")
        let ws = workspace([project("app", at: "/work/app", worktrees: [main, feat])])
        let r = resolver(ws, in: "/work/app-feat/x")
        #expect(try r.worktree(nil).id == feat.id)
        #expect(try r.worktree("  ").id == feat.id)
        #expect(try r.project(nil).name == "app")
    }

    @Test func outsideAnyProjectTheErrorNamesTheFlag() {
        let ws = workspace([project("app", at: "/work/app", worktrees: [worktree("/work/app", isMain: true)])])
        let r = resolver(ws, in: "/elsewhere")
        #expect(failure { () throws(ControlError) in try r.project(nil) }?.message.contains("--project") == true)
        #expect(failure { () throws(ControlError) in try r.worktree(nil) }?.message.contains("--worktree") == true)
    }

    @Test func aProjectFolderOutsideItsWorktreesStillStandsForTheCurrentProject() throws {
        let linked = worktree("/wt/feat", branch: "feat")
        let ws = workspace([project("app", at: "/work/app", worktrees: [linked])])
        #expect(try resolver(ws, in: "/work/app/src").project(nil).name == "app")
        #expect(resolver(ws, in: "/work/app/src").currentWorktree == nil)
    }

    // MARK: Selector precedence

    @Test func anIDWinsOverAName() throws {
        let a = worktree("/work/a", branch: "a"), b = worktree("/work/b", branch: a.id.uuidString)
        let p = project("app", at: "/work/a", worktrees: [a, b])
        let ws = workspace([p])
        #expect(try resolver(ws).worktree(a.id.uuidString).id == a.id)
        #expect(try resolver(ws).project(p.id.uuidString).id == p.id)
    }

    @Test func anExactPathWinsOverANameThatLooksLikeIt() throws {
        let a = worktree("/work/a", branch: "/work/b"), b = worktree("/work/b", branch: "b")
        let ws = workspace([project("app", at: "/work/a", worktrees: [a, b])])
        #expect(try resolver(ws).worktree("/work/b").id == b.id)
    }

    @Test func aPathInsideAWorktreeFindsTheDeepestOne() throws {
        let main = worktree("/work/app", isMain: true), nested = worktree("/work/app/.wt/feat", branch: "feat")
        let ws = workspace([project("app", at: "/work/app", worktrees: [main, nested])])
        #expect(try resolver(ws).worktree("/work/app/.wt/feat/src/a.swift").id == nested.id)
        #expect(try resolver(ws).worktree("/work/app/src").id == main.id)
        #expect(failure { () throws(ControlError) in try resolver(ws).worktree("/work/application") } != nil)
    }

    @Test func aProjectFolderPathFindsItsMainCheckoutAndItsProject() throws {
        let main = worktree("/wt/main", branch: "main", isMain: true), feat = worktree("/wt/feat", branch: "feat")
        let ws = workspace([project("app", at: "/work/app", worktrees: [feat, main])])
        #expect(try resolver(ws).worktree("/work/app").id == main.id)
        #expect(try resolver(ws).project("/work/app").name == "app")
        #expect(try resolver(ws).project("/wt/feat/deep/file").name == "app")
    }

    @Test func theDeepestProjectContainingAPathWins() throws {
        let outer = project("outer", at: "/work", worktrees: [worktree("/work", isMain: true)])
        let inner = project("inner", at: "/work/inner", worktrees: [worktree("/work/inner", isMain: true)])
        let ws = workspace([outer, inner])
        #expect(try resolver(ws).project("/work/inner/src").name == "inner")
        #expect(try resolver(ws).project("/work/other").name == "outer")
    }

    @Test func nameMatchingPrefersExactOverCaseInsensitive() throws {
        let upper = worktree("/work/Feat", branch: "Feat"), lower = worktree("/work/x", branch: "feat")
        let ws = workspace([project("app", at: "/work/app", worktrees: [upper, lower])])
        #expect(try resolver(ws).worktree("feat").id == lower.id)
        #expect(try resolver(ws).worktree("Feat").id == upper.id)
        #expect(failure { () throws(ControlError) in try resolver(ws).worktree("FEAT") }?.candidates.count == 2)
    }

    @Test func aCaseInsensitiveNameThatFitsOneIsFound() throws {
        let feat = worktree("/work/Feature-X", branch: "Feature/X")
        let ws = workspace([project("App", at: "/work/app", worktrees: [feat])])
        #expect(try resolver(ws).worktree("feature/x").id == feat.id)
        #expect(try resolver(ws).worktree("feature-x").id == feat.id)
        #expect(try resolver(ws).project("app").name == "App")
    }

    @Test func aFolderNameFindsAWorktreeWithAnotherBranch() throws {
        let feat = worktree("/wt/login-fix", branch: "fix/login")
        let ws = workspace([project("app", at: "/work/app", worktrees: [feat])])
        #expect(try resolver(ws).worktree("login-fix").id == feat.id)
        #expect(try resolver(ws).worktree("fix/login").id == feat.id)
    }

    // MARK: Ambiguity

    @Test func aProjectNameFittingTwoAcrossIslandsListsTheirFolders() throws {
        let a = project("app", at: "/work/one/app", worktrees: [])
        let b = project("app", at: "/work/two/app", worktrees: [])
        let ws = workspace([a], secondIsland: [b])
        let error = try #require(failure { () throws(ControlError) in try resolver(ws).project("app") })
        #expect(error.candidates == ["/work/one/app", "/work/two/app"])
        // A candidate is something the next attempt can pass.
        #expect(try resolver(ws).project(error.candidates[1]).id == b.id)
    }

    @Test func theSameBranchInTwoProjectsIsAmbiguousWithoutAContext() throws {
        let a = worktree("/work/a-fix", branch: "fix"), b = worktree("/work/b-fix", branch: "fix")
        let ws = workspace([project("a", at: "/work/a", worktrees: [a]), project("b", at: "/work/b", worktrees: [b])])
        let error = try #require(failure { () throws(ControlError) in try resolver(ws, in: "/elsewhere").worktree("fix") })
        #expect(error.candidates == ["/work/a-fix", "/work/b-fix"])
        #expect(try resolver(ws).worktree(error.candidates[0]).id == a.id)
    }

    @Test func theCurrentProjectWinsTheSameBranch() throws {
        let am = worktree("/work/a", isMain: true), a = worktree("/work/a-fix", branch: "fix")
        let b = worktree("/work/b-fix", branch: "fix")
        let ws = workspace([project("a", at: "/work/a", worktrees: [am, a]), project("b", at: "/work/b", worktrees: [b])])
        #expect(try resolver(ws, in: "/work/a").worktree("fix").id == a.id)
        #expect(try resolver(ws, in: "/work/b-fix").worktree("fix").id == b.id)
    }

    @Test func twoMatchesInTheCurrentProjectStayAmbiguous() throws {
        let one = worktree("/work/one", branch: "fix"), two = worktree("/work/fix", branch: "other")
        let ws = workspace([project("a", at: "/work/a", worktrees: [worktree("/work/a", isMain: true), one, two])])
        let error = try #require(failure { () throws(ControlError) in try resolver(ws, in: "/work/a").worktree("fix") })
        #expect(error.candidates == ["/work/fix", "/work/one"])
    }

    @Test func aMainCheckoutIsFoundByItsBranchOrFolder() throws {
        let main = worktree("/work/app", branch: "main", isMain: true)
        let ws = workspace([project("app", at: "/work/app", worktrees: [main])])
        #expect(try resolver(ws).worktree("main").id == main.id)
        #expect(try resolver(ws).worktree("app").id == main.id)
    }

    @Test func oneFolderTrackedTwiceListsIDsSoTheyCanBeTold() throws {
        let a = worktree("/work/shared", branch: "x"), b = worktree("/work/shared", branch: "x")
        let ws = workspace([project("a", at: "/work/a", worktrees: [a]), project("b", at: "/work/b", worktrees: [b])])
        let error = try #require(failure { () throws(ControlError) in try resolver(ws, in: "/elsewhere").worktree("x") })
        #expect(Set(error.candidates) == [a.id.uuidString, b.id.uuidString])
        #expect(try resolver(ws).worktree(a.id.uuidString).id == a.id)
    }

    // MARK: No match

    @Test func aMissingNameSaysSoAndListsNothingWhenNothingIsClose() throws {
        let ws = workspace([project("app", at: "/work/app", worktrees: [worktree("/work/app", branch: "main", isMain: true)])])
        let error = try #require(failure { () throws(ControlError) in try resolver(ws).worktree("zzz") })
        #expect(error.message == "No worktree matches \"zzz\".")
        #expect(error.candidates.isEmpty)
        let projectError = try #require(failure { () throws(ControlError) in try resolver(ws).project("zzz") })
        #expect(projectError.message == "No project matches \"zzz\".")
    }

    @Test func closeNamesAreOnlyListedNeverSelected() throws {
        let feat = worktree("/work/login-page", branch: "feat/login-page")
        let ws = workspace([project("application", at: "/work/app", worktrees: [feat])])
        let error = try #require(failure { () throws(ControlError) in try resolver(ws).worktree("login") })
        #expect(error.candidates == ["/work/login-page"])
        let projectError = try #require(failure { () throws(ControlError) in try resolver(ws).project("app") })
        #expect(projectError.candidates == ["/work/app"])
    }

    @Test func aRelativeLookingSelectorIsAName() {
        let ws = workspace([project("app", at: "/work/app", worktrees: [worktree("/work/app", isMain: true)])])
        #expect(failure { () throws(ControlError) in try resolver(ws).worktree("./app") } != nil)
    }
}
