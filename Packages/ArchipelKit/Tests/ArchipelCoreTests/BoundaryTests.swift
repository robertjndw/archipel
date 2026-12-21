import Foundation
import Testing
@testable import ArchipelCore

struct BoundaryTests {
    private let projectJSON = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"app","folderURL":"file:///code/app/","worktrees":[]}"#

    @Test func islandsSavedBeforeBoundariesDecodeAsFullAccess() throws {
        let json = #"{"id":"7F9619FF-8B86-D011-B42D-00C04FC964FF","name":"i","symbol":"star","tint":"blue","projects":[\#(projectJSON)]}"#
        let island = try JSONDecoder().decode(Island.self, from: Data(json.utf8))
        #expect(island.boundary == .fullAccess)
        #expect(island.projects[0].boundary == nil)
    }

    @Test func boundariesRoundTrip() throws {
        var project = makeProject()
        project.boundary = .fullAccess
        let island = Island(name: "i", projects: [project], boundary: .worktreeOnly)
        let decoded = try JSONDecoder().decode(Island.self, from: JSONEncoder().encode(island))
        #expect(decoded == island)
        #expect(decoded.boundary == .worktreeOnly)
        #expect(decoded.projects[0].boundary == .fullAccess)
    }

    @Test func unknownRawValueDecodesAsWorktreeOnly() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"app","folderURL":"file:///code/app/","worktrees":[],"boundary":"vmOnly"}"#
        let project = try JSONDecoder().decode(Project.self, from: Data(json.utf8))
        #expect(project.boundary == .worktreeOnly)
    }

    @Test func resolutionPrefersProjectThenIsland() {
        let inherits = makeProject("a")
        var overrides = makeProject("b")
        overrides.boundary = .fullAccess
        let ws = Workspace(islands: [Island(name: "i", projects: [inherits, overrides], boundary: .worktreeOnly)])
        #expect(ws.boundary(forWorktree: inherits.worktrees[0].id) == .worktreeOnly)
        #expect(ws.boundary(forWorktree: overrides.worktrees[0].id) == .fullAccess)
        #expect(ws.boundary(forWorktree: UUID()) == .fullAccess)
    }

    @Test func stricterPicksWorktreeOnlyWhicheverSideItIsOn() {
        #expect(Boundary.stricter(.fullAccess, .fullAccess) == .fullAccess)
        #expect(Boundary.stricter(.fullAccess, .worktreeOnly) == .worktreeOnly)
        #expect(Boundary.stricter(.worktreeOnly, .fullAccess) == .worktreeOnly)
        #expect(Boundary.stricter(.worktreeOnly, .worktreeOnly) == .worktreeOnly)
    }

    @Test func sessionsSavedBeforeTheFloorFollowTheirWorktree() throws {
        let json = #"{"id":"8F9619FF-8B86-D011-B42D-00C04FC964FF","title":"Claude Code","agent":"claude","createdAt":0}"#
        let session = try JSONDecoder().decode(Session.self, from: Data(json.utf8))
        #expect(session.boundary == nil)
        let encoded = String(decoding: try JSONEncoder().encode(session), as: UTF8.self)
        #expect(!encoded.contains("boundary"))
    }

    @Test func aSessionsFloorRoundTrips() throws {
        let session = Session(title: "Claude Code", agent: AgentKind(rawValue: "claude"), createdAt: Date(timeIntervalSinceReferenceDate: 0), boundary: .worktreeOnly)
        let decoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        #expect(decoded.boundary == .worktreeOnly)
        #expect(decoded == session)
    }

    @Test func movingAProjectKeepsItsOverride() {
        var overrides = makeProject("b")
        overrides.boundary = .worktreeOnly
        var ws = Workspace(islands: [Island(name: "one", projects: [overrides]), Island(name: "two")])
        ws.moveProject(id: overrides.id, to: ws.islands[1].id)
        #expect(ws.project(id: overrides.id)?.boundary == .worktreeOnly)
    }
}
