import Foundation
import Testing
@testable import ArchipelCore

struct CloneLocationTests {
    let home = URL(fileURLWithPath: "/Users/me", isDirectory: true)
    let root = URL(fileURLWithPath: "/Users/me/.archipel/worktrees", isDirectory: true)

    private func project(_ path: String) -> Project {
        Project(name: (path as NSString).lastPathComponent, folderURL: URL(fileURLWithPath: path, isDirectory: true))
    }

    private func suggest(_ island: Island, _ others: [Island] = []) -> URL {
        CloneLocation.suggestedParent(
            for: island, in: Workspace(islands: [island] + others), worktreesRoot: root, home: home)
    }

    @Test func explicitDirectoryWins() {
        let dir = URL(fileURLWithPath: "/Volumes/Code", isDirectory: true)
        let island = Island(name: "A", projects: [project("/Users/me/Work/a")], cloneDirectory: dir)
        #expect(suggest(island) == dir)
    }

    @Test func majorityParentWins() {
        let island = Island(name: "A", projects: [
            project("/Users/me/Work/a"), project("/Users/me/Play/b"), project("/Users/me/Work/c"),
        ])
        #expect(suggest(island).path == "/Users/me/Work")
        #expect(suggest(island).hasDirectoryPath)
    }

    @Test func fallsBackToOtherIslands() {
        let empty = Island(name: "A")
        let other = Island(name: "B", projects: [project("/Users/me/Code/x"), project("/Users/me/Code/y")])
        #expect(suggest(empty, [other]).path == "/Users/me/Code")
    }

    @Test func ownIslandBeatsOthers() {
        let island = Island(name: "A", projects: [project("/Users/me/Mine/a")])
        let other = Island(name: "B", projects: [project("/Users/me/Code/x"), project("/Users/me/Code/y")])
        #expect(suggest(island, [other]).path == "/Users/me/Mine")
    }

    @Test func ignoresWorktreesRootAndHomeLevelProjects() {
        let island = Island(name: "A", projects: [
            project("/Users/me/.archipel/worktrees/a/main"),
            project("/Users/me/loose"),
            project("/top"),
            project("/Users/me/Work/a"),
        ])
        #expect(suggest(island).path == "/Users/me/Work")
    }

    @Test func fallsBackToDeveloperFolder() {
        let island = Island(name: "A", projects: [project("/Users/me/loose"), project("/Users/me/.archipel/worktrees/z")])
        let result = suggest(island)
        #expect(result.path == "/Users/me/Developer")
        #expect(result.hasDirectoryPath)
    }

    @Test func tieGoesToFirstProject() {
        let island = Island(name: "A", projects: [
            project("/Users/me/B/a"), project("/Users/me/A/b"), project("/Users/me/A/c"), project("/Users/me/B/d"),
        ])
        #expect(suggest(island).path == "/Users/me/B")
    }

    @Test func standardizesBeforeComparing() {
        let island = Island(name: "A", projects: [
            project("/Users/me/Work/../Work/a"), project("/Users/me/Play/b"), project("/Users/me/Work/c"),
        ])
        #expect(suggest(island).path == "/Users/me/Work")
    }
}

struct IslandCloneDirectoryTests {
    @Test func decodesWithoutKey() throws {
        let id = UUID()
        let json = #"{"id":"\#(id.uuidString)","name":"A","symbol":"star","tint":"blue","projects":[]}"#
        let island = try JSONDecoder().decode(Island.self, from: Data(json.utf8))
        #expect(island.cloneDirectory == nil)
        #expect(island.id == id)
    }

    @Test func roundTripsWithKey() throws {
        let dir = URL(fileURLWithPath: "/Users/me/Code", isDirectory: true)
        let island = Island(name: "A", cloneDirectory: dir)
        let back = try JSONDecoder().decode(Island.self, from: JSONEncoder().encode(island))
        #expect(back.cloneDirectory == dir)
        #expect(back == island)
    }

    @Test func workspaceSetsAndClearsDirectory() {
        var ws = Workspace()
        let id = ws.islands[0].id
        let dir = URL(fileURLWithPath: "/Users/me/Code", isDirectory: true)
        ws.setCloneDirectory(dir, ofIsland: id)
        #expect(ws.islands[0].cloneDirectory == dir)
        ws.setCloneDirectory(nil, ofIsland: id)
        #expect(ws.islands[0].cloneDirectory == nil)
    }
}
