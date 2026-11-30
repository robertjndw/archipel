import Foundation
import Testing
@testable import ArchipelCore

struct OrchestratorPermissionPolicyTests {
    private static let allow = PermissionAskOption(id: "allow", kind: .allowOnce, name: "Allow")
    private static let always = PermissionAskOption(id: "always", kind: .allowAlways, name: "Always")
    private static let reject = PermissionAskOption(id: "reject", kind: .rejectOnce, name: "Reject")
    private static let rejectForever = PermissionAskOption(id: "never", kind: .rejectAlways, name: "Never")
    private static let other = PermissionAskOption(id: "other", kind: .other, name: "Other")
    private static let allOptions = [allow, always, reject, rejectForever, other]

    private let root = URL(fileURLWithPath: "/repo")

    private func ask(
        _ kind: PermissionToolKind,
        paths: [String] = ["/repo/a.swift"],
        options: [PermissionAskOption] = allOptions
    ) -> PermissionAsk {
        PermissionAsk(id: "1", sessionID: UUID(), toolKind: kind, title: "t", paths: paths, options: options)
    }

    // MARK: table

    private func expected(
        _ tool: PermissionToolKind, role: RunRole, task: TaskKind?, autonomy: RunAutonomy
    ) -> PermissionDecision {
        if autonomy == .askEverything { return .askUser }
        switch tool {
        case .switchMode, .execute, .fetch, .other:
            return .askUser
        case .read, .search, .think:
            return .answer(optionID: "allow")
        case .edit, .delete, .move:
            if role == .worker && task == .write { return .answer(optionID: "allow") }
            return .answer(optionID: "reject")
        }
    }

    @Test func decisionTable() {
        let tasks: [TaskKind?] = [nil, .write, .readOnly]
        for tool in PermissionToolKind.allCases {
            for role in [RunRole.planner, .worker, .reviewer] {
                for task in tasks {
                    for autonomy in [RunAutonomy.handsOff, .milestoneSignOff, .askEverything] {
                        let paths = tool == .move ? ["/repo/a.swift", "/repo/b.swift"] : ["/repo/a.swift"]
                        let got = PermissionPolicy.decide(
                            ask(tool, paths: paths), role: role, taskKind: task, autonomy: autonomy, worktree: root)
                        #expect(
                            got == expected(tool, role: role, task: task, autonomy: autonomy),
                            "\(tool) \(role) \(String(describing: task)) \(autonomy)")
                    }
                }
            }
        }
    }

    @Test func planningRolesRejectEditsEvenOnWriteTask() {
        for role in [RunRole.planner, .reviewer] {
            let d = PermissionPolicy.decide(
                ask(.edit), role: role, taskKind: .write, autonomy: .handsOff, worktree: root)
            #expect(d == .answer(optionID: "reject"))
        }
    }

    // MARK: options

    @Test func onlyAllowAlwaysOfferedAsksUser() {
        let d = PermissionPolicy.decide(
            ask(.read, options: [Self.always]), role: .worker, taskKind: .write,
            autonomy: .handsOff, worktree: root)
        #expect(d == .askUser)
    }

    @Test func noOptionsAsksUser() {
        let d = PermissionPolicy.decide(
            ask(.read, options: []), role: .worker, taskKind: .write, autonomy: .handsOff, worktree: root)
        #expect(d == .askUser)
    }

    @Test func otherKindOptionIsNeverPicked() {
        let d = PermissionPolicy.decide(
            ask(.read, options: [Self.other]), role: .worker, taskKind: .write,
            autonomy: .handsOff, worktree: root)
        #expect(d == .askUser)
    }

    @Test func rejectPicksRejectOnce() {
        let d = PermissionPolicy.decide(
            ask(.edit, options: [Self.always, Self.rejectForever, Self.reject]), role: .reviewer,
            taskKind: nil, autonomy: .handsOff, worktree: root)
        #expect(d == .answer(optionID: "reject"))
    }

    @Test func rejectAlwaysAloneAsksUser() {
        let d = PermissionPolicy.decide(
            ask(.edit, options: [Self.rejectForever]), role: .reviewer, taskKind: nil,
            autonomy: .handsOff, worktree: root)
        #expect(d == .askUser)
    }

    // MARK: paths in decisions

    @Test func mixedPathsAskUser() {
        let d = PermissionPolicy.decide(
            ask(.edit, paths: ["/repo/a.swift", "/elsewhere/b.swift"]), role: .worker,
            taskKind: .write, autonomy: .handsOff, worktree: root)
        #expect(d == .askUser)
    }

    @Test func aReadOutsideTheWorktreeAsksUser() {
        for tool in [PermissionToolKind.read, .search] {
            let d = PermissionPolicy.decide(
                ask(tool, paths: ["/Users/someone/.ssh/id_ed25519"]), role: .worker, taskKind: .write,
                autonomy: .handsOff, worktree: root)
            #expect(d == .askUser)
        }
    }

    @Test func aReadThatNamesNothingAsksUserButThinkingDoesNot() {
        for tool in [PermissionToolKind.read, .search] {
            let d = PermissionPolicy.decide(
                ask(tool, paths: []), role: .worker, taskKind: .write, autonomy: .handsOff, worktree: root)
            #expect(d == .askUser)
        }
        let thinking = PermissionPolicy.decide(
            ask(.think, paths: []), role: .planner, taskKind: nil, autonomy: .handsOff, worktree: root)
        #expect(thinking == .answer(optionID: "allow"))
    }

    @Test func changingTheWorktreeRootItselfAsksUser() {
        for (tool, paths) in [(PermissionToolKind.delete, ["/repo"]), (.move, ["/repo", "/repo/elsewhere"]), (.edit, ["/repo/."])] {
            let d = PermissionPolicy.decide(
                ask(tool, paths: paths), role: .worker, taskKind: .write, autonomy: .handsOff, worktree: root)
            #expect(d == .askUser)
        }
        let reading = PermissionPolicy.decide(
            ask(.read, paths: ["/repo"]), role: .reviewer, taskKind: nil, autonomy: .handsOff, worktree: root)
        #expect(reading == .answer(optionID: "allow"))
    }

    @Test func aReadInsideTheWorktreeIncludingItsGitDirectoryIsAllowed() {
        for paths in [["/repo/a.swift"], ["/repo/.git/HEAD"]] {
            let d = PermissionPolicy.decide(
                ask(.read, paths: paths), role: .reviewer, taskKind: nil, autonomy: .handsOff, worktree: root)
            #expect(d == .answer(optionID: "allow"))
        }
    }

    @Test func aMoveWithOneReportedEndAsksUser() {
        let d = PermissionPolicy.decide(
            ask(.move, paths: ["/repo/a.swift"]), role: .worker, taskKind: .write, autonomy: .handsOff, worktree: root)
        #expect(d == .askUser)
    }

    @Test func emptyPathsOnEditAskUser() {
        let d = PermissionPolicy.decide(
            ask(.edit, paths: []), role: .worker, taskKind: .write, autonomy: .handsOff, worktree: root)
        #expect(d == .askUser)
    }

    @Test func outsidePathAsksUserNotRejects() {
        let d = PermissionPolicy.decide(
            ask(.move, paths: ["/etc/passwd"]), role: .worker, taskKind: .write,
            autonomy: .milestoneSignOff, worktree: root)
        #expect(d == .askUser)
    }

    // MARK: isInside

    /// A temp directory whose symlinks are already resolved, removed when the test ends.
    private final class Sandbox {
        let base: URL
        let tree: URL
        let outside: URL

        init() throws {
            let raw = FileManager.default.temporaryDirectory
                .appendingPathComponent("perm-policy-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
            base = raw.resolvingSymlinksInPath()
            tree = base.appendingPathComponent("repo")
            outside = base.appendingPathComponent("outside")
            try FileManager.default.createDirectory(
                at: tree.appendingPathComponent("src/nested"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try Data().write(to: tree.appendingPathComponent("src/nested/file.swift"))
            try Data().write(to: tree.appendingPathComponent(".gitignore"))
        }

        deinit { try? FileManager.default.removeItem(at: base) }

        func path(_ rel: String) -> String { tree.path + "/" + rel }
    }

    @Test func nestedFileIsInside() throws {
        let s = try Sandbox()
        #expect(PermissionPolicy.isInside(s.path("src/nested/file.swift"), worktree: s.tree))
    }

    /// The root can be read, but a change has to name something in it: deleting or moving the
    /// root would take the whole worktree.
    @Test func rootItselfCanBeReadButNotChanged() throws {
        let s = try Sandbox()
        #expect(!PermissionPolicy.isInside(s.tree.path, worktree: s.tree))
        #expect(PermissionPolicy.isInside(s.tree.path, worktree: s.tree, allowingGitDirectory: true, allowingRoot: true))
    }

    @Test func siblingSharingPrefixIsOutside() throws {
        let s = try Sandbox()
        let sibling = s.base.appendingPathComponent("repo-other")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        #expect(!PermissionPolicy.isInside(sibling.appendingPathComponent("x").path, worktree: s.tree))
        #expect(!PermissionPolicy.isInside(sibling.path, worktree: s.tree))
    }

    @Test func dotDotEscapeIsOutside() throws {
        let s = try Sandbox()
        #expect(!PermissionPolicy.isInside(s.path("src/../../outside/x"), worktree: s.tree))
        #expect(!PermissionPolicy.isInside(s.path("../outside"), worktree: s.tree))
    }

    @Test func dotDotThatStaysInsideIsInside() throws {
        let s = try Sandbox()
        #expect(PermissionPolicy.isInside(s.path("src/nested/../nested/file.swift"), worktree: s.tree))
    }

    @Test func relativePathIsOutside() throws {
        let s = try Sandbox()
        #expect(!PermissionPolicy.isInside("src/nested/file.swift", worktree: s.tree))
        #expect(!PermissionPolicy.isInside("./file.swift", worktree: s.tree))
        #expect(!PermissionPolicy.isInside("", worktree: s.tree))
    }

    @Test func newFileInExistingDirectoryIsInside() throws {
        let s = try Sandbox()
        #expect(PermissionPolicy.isInside(s.path("src/new.swift"), worktree: s.tree))
    }

    @Test func newFileInNewDirectoryIsInside() throws {
        let s = try Sandbox()
        #expect(PermissionPolicy.isInside(s.path("a/b/c/new.swift"), worktree: s.tree))
    }

    @Test func newFileOutsideStaysOutside() throws {
        let s = try Sandbox()
        #expect(!PermissionPolicy.isInside(s.base.path + "/nope/a/new.swift", worktree: s.tree))
    }

    /// A tool that tidies the path before writing would turn `missing/../link` into `link` and
    /// write through the symlink, which was never looked at on the way.
    @Test func steppingBackOverAMissingFolderOntoASymlinkIsOutside() throws {
        let s = try Sandbox()
        try FileManager.default.createSymbolicLink(
            at: s.tree.appendingPathComponent("link"), withDestinationURL: s.outside)
        #expect(!PermissionPolicy.isInside(s.path("nope/../link/authorized_keys"), worktree: s.tree))
        #expect(!PermissionPolicy.isInside(s.path("nope/deeper/../../link/x"), worktree: s.tree))
    }

    @Test func symlinkedDirectoryPointingOutsideIsOutside() throws {
        let s = try Sandbox()
        try FileManager.default.createSymbolicLink(
            at: s.tree.appendingPathComponent("link"), withDestinationURL: s.outside)
        #expect(!PermissionPolicy.isInside(s.path("link"), worktree: s.tree))
        #expect(!PermissionPolicy.isInside(s.path("link/new.swift"), worktree: s.tree))
        #expect(!PermissionPolicy.isInside(s.path("link/deeper/new.swift"), worktree: s.tree))
    }

    @Test func dotDotAfterSymlinkFollowsTheLink() throws {
        let s = try Sandbox()
        let deep = s.outside.appendingPathComponent("deep")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: s.tree.appendingPathComponent("link"), withDestinationURL: deep)
        // Lexically this is repo/x, but the kernel resolves it to outside/x.
        #expect(!PermissionPolicy.isInside(s.path("link/../x"), worktree: s.tree))
    }

    @Test func danglingSymlinkIsOutside() throws {
        let s = try Sandbox()
        try FileManager.default.createSymbolicLink(
            at: s.tree.appendingPathComponent("dangling"),
            withDestinationURL: s.outside.appendingPathComponent("not-there"))
        #expect(!PermissionPolicy.isInside(s.path("dangling"), worktree: s.tree))
    }

    @Test func symlinkInsideWorktreeToInsideIsInside() throws {
        let s = try Sandbox()
        try FileManager.default.createSymbolicLink(
            at: s.tree.appendingPathComponent("alias"),
            withDestinationURL: s.tree.appendingPathComponent("src"))
        #expect(PermissionPolicy.isInside(s.path("alias/nested/file.swift"), worktree: s.tree))
    }

    @Test func worktreeBehindSymlinkWorksEitherWay() throws {
        let s = try Sandbox()
        let alias = s.base.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: s.tree)
        let real = s.path("src/nested/file.swift")
        let viaAlias = alias.path + "/src/nested/file.swift"
        let newViaAlias = alias.path + "/src/new.swift"
        // Worktree given as the symlink, path given either way.
        #expect(PermissionPolicy.isInside(real, worktree: alias))
        #expect(PermissionPolicy.isInside(viaAlias, worktree: alias))
        #expect(PermissionPolicy.isInside(newViaAlias, worktree: alias))
        // Worktree given as the real path, path given through the symlink.
        #expect(PermissionPolicy.isInside(viaAlias, worktree: s.tree))
        #expect(!PermissionPolicy.isInside(s.outside.path, worktree: alias))
    }

    @Test func systemTmpSymlinkIsHandled() throws {
        let dir = URL(fileURLWithPath: "/tmp/perm-policy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(PermissionPolicy.isInside(dir.path + "/new.swift", worktree: dir))
        #expect(PermissionPolicy.isInside("/private" + dir.path + "/new.swift", worktree: dir))
    }

    @Test func gitDirectoryAndContentsAreOutside() throws {
        let s = try Sandbox()
        try FileManager.default.createDirectory(
            at: s.tree.appendingPathComponent(".git/hooks"), withIntermediateDirectories: true)
        try Data().write(to: s.tree.appendingPathComponent(".git/hooks/pre-commit"))
        #expect(!PermissionPolicy.isInside(s.path(".git"), worktree: s.tree))
        #expect(!PermissionPolicy.isInside(s.path(".git/hooks/pre-commit"), worktree: s.tree))
        #expect(!PermissionPolicy.isInside(s.path(".git/config"), worktree: s.tree))
        #expect(!PermissionPolicy.isInside(s.path("src/../.git/config"), worktree: s.tree))
        #expect(!PermissionPolicy.isInside(s.path(".GIT/config"), worktree: s.tree))
    }

    @Test func gitFileInLinkedWorktreeIsOutside() throws {
        let s = try Sandbox()
        try Data("gitdir: /elsewhere".utf8).write(to: s.tree.appendingPathComponent(".git"))
        #expect(!PermissionPolicy.isInside(s.path(".git"), worktree: s.tree))
    }

    @Test func gitIgnoreAtRootIsInside() throws {
        let s = try Sandbox()
        #expect(PermissionPolicy.isInside(s.path(".gitignore"), worktree: s.tree))
        #expect(PermissionPolicy.isInside(s.path(".github/workflows/ci.yml"), worktree: s.tree))
    }

    @Test func nestedGitNamedDirectoryIsStillInside() throws {
        let s = try Sandbox()
        // Only the worktree's own .git is protected here; submodules and vendored repos are not this check's job.
        #expect(PermissionPolicy.isInside(s.path("vendor/.git/config"), worktree: s.tree))
    }
}
