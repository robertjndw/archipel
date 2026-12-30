import ArchipelCore
import Foundation
import RemoteFolderKit
import Testing
@testable import RemoteKit

@Suite struct RetiredMachinesTests {
    @Test func projectsInAnArchivedIslandGetTheirMachineBack() throws {
        let machine = Machine(name: "Studio", destination: try #require(SSHDestination("alex@studio.local")))
        let folder = try #require(RemotePath(machine: machine.id, absolutePath: "/home/alex/orbit")).url(isDirectory: true)
        var workspace = Workspace(islands: [Island(name: "Home"), Island(name: "Work", projects: [Project(name: "Orbit", folderURL: folder)])])
        workspace.archiveIsland(id: workspace.islands[1].id)
        #expect(workspace.islands.flatMap(\.projects).isEmpty)
        func isInUse(_ id: UUID) -> Bool { workspace.projectsOfAllIslands.contains { RemotePath($0.folderURL)?.machine == id } }
        var retired = RetiredMachines()
        retired.retire(machine, isInUse: isInUse)
        #expect(retired.id(at: machine.destination, isInUse: isInUse) == machine.id)
    }

    @Test func aMachineAddedAgainGetsItsProjectsBack() throws {
        let machine = Machine(name: "Studio", destination: try #require(SSHDestination("alex@studio.local")))
        let spare = Machine(name: "Spare", destination: try #require(SSHDestination("spare")))
        var used: Set<UUID> = [machine.id]
        var retired = RetiredMachines()
        retired.retire(machine) { used.contains($0) }
        retired.retire(spare) { used.contains($0) }
        #expect(retired.id(at: machine.destination) { used.contains($0) } == machine.id)
        #expect(retired.id(at: spare.destination) { _ in true } == nil)
        #expect(retired.id(at: try #require(SSHDestination("root@studio.local"))) { _ in true } == nil)
        #expect(try JSONDecoder().decode(RetiredMachines.self, from: JSONEncoder().encode(retired)) == retired)
        used = []
        #expect(retired.id(at: machine.destination) { used.contains($0) } == nil)
        retired.returned(machine.id)
        #expect(retired == RetiredMachines())
    }
}
