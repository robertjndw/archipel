import ArchipelCore
import Foundation
import Testing

struct WorktreeListingTests {
    private func project(_ name: String, worktrees: Int) -> Project {
        var project = Project(name: name, folderURL: URL(fileURLWithPath: "/code/\(name)"))
        project.worktrees = (0..<worktrees).map { Worktree(path: URL(fileURLWithPath: "/code/\(name)-\($0)")) }
        return project
    }

    @Test func aWorktreeThatComesOrGoesIsAnimated() {
        let projects = [project("app", worktrees: 3), project("site", worktrees: 1)]
        var fewer = projects
        fewer[0].worktrees.remove(at: 1)
        #expect(WorktreeListing(fewer).isSameProjectsWithOtherWorktrees(than: WorktreeListing(projects)))
        #expect(WorktreeListing(projects).isSameProjectsWithOtherWorktrees(than: WorktreeListing(fewer)))
    }

    @Test func aProjectThatComesOrGoesIsNot() {
        let app = project("app", worktrees: 3), site = project("site", worktrees: 1)
        var smaller = app
        smaller.worktrees.removeLast()
        #expect(!WorktreeListing([app, site]).isSameProjectsWithOtherWorktrees(than: WorktreeListing([app])))
        #expect(!WorktreeListing([app]).isSameProjectsWithOtherWorktrees(than: WorktreeListing([app, site])))
        #expect(!WorktreeListing([smaller, site]).isSameProjectsWithOtherWorktrees(than: WorktreeListing([app])))
    }

    @Test func aDroppedProjectDoesNotChangeTheListing() {
        let app = project("app", worktrees: 3), site = project("site", worktrees: 1)
        #expect(WorktreeListing([app, site]) == WorktreeListing([site, app]))
    }

    @Test func theFirstListingIsNotAnimated() {
        #expect(!WorktreeListing([project("app", worktrees: 2)]).isSameProjectsWithOtherWorktrees(than: nil))
    }
}
