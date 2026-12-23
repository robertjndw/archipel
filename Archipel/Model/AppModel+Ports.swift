import AppKit
import ArchipelCore
import Foundation
import RemoteKit

/// Pages of servers on other machines. `localhost` in a project on a machine means that machine, in
/// a terminal's text as well as in the address of a web tab, which is saved the way it is there.
/// Only on the way to a browser does it become a port of this Mac.
extension AppModel {
    /// Where the session's program can be asked about, while its machine is connected.
    func remotePlace(of id: Session.ID) -> DevServerMonitor.Remote? {
        guard let state = remoteSessions[id], state.stage == .shown, let session = workspace.session(id: id)?.remoteID,
              let connection = remoteMachines.connections[state.machine], connection.system != nil, let machine = connection.remote
        else { return nil }
        return .init(machine: machine, session: session)
    }

    /// The address and its machine, when `url` leads to a machine's own servers.
    private func serverAddress(_ url: URL, in worktreeID: Worktree.ID?) -> (LoopbackAddress, Machine.ID)? {
        guard let machine = worktreeID.flatMap(workspace.worktree(id:))?.path.machineID, let address = LoopbackAddress(url) else { return nil }
        return (address, machine)
    }

    /// What to open for `url` on this Mac. Listens here for as long as the session, tab or worktree
    /// `owner` exists, so only call it for something the user opened.
    private func reachable(_ address: LoopbackAddress, on id: Machine.ID, for owner: UUID) async throws -> URL {
        guard settings.remoteMachinesEnabled, let machine = remoteMachines.machine(id), let remote = remoteMachines.connection(to: machine).remote else {
            throw RemoteError.notConnected
        }
        guard let url = address.on(port: try await remote.ports.open(address.port, for: owner)) else { throw RemoteError.noFreePort }
        return url
    }

    /// Opens a link of the worktree in the browser.
    func openInBrowser(_ url: URL, in worktreeID: Worktree.ID?, for owner: UUID? = nil) {
        reach(url, in: worktreeID, for: owner) { NSWorkspace.shared.open($0) }
    }

    /// Copies an address that works in a browser on this Mac.
    func copyWebAddress(_ url: URL, in worktreeID: Worktree.ID?, for owner: UUID? = nil) {
        reach(url, in: worktreeID, for: owner) { [weak self] in self?.copyToPasteboard($0.absoluteString) }
    }

    private func reach(_ url: URL, in worktreeID: Worktree.ID?, for owner: UUID?, then use: @escaping (URL) -> Void) {
        guard let worktreeID, let (address, machine) = serverAddress(url, in: worktreeID) else { return use(url) }
        Task {
            do { use(try await reachable(address, on: machine, for: owner ?? worktreeID)) } catch { problem = error.localizedDescription }
        }
    }

    /// Creates the page of a web tab, if it has none for that address.
    func openWebPage(_ url: URL, in tab: Tab.ID) {
        guard let (address, machine) = serverAddress(url, in: workspace.worktree(containingTab: tab)?.id) else { return webPages.open(tab, url: url) }
        webPages.open(tab, url: url) { [weak self] in
            guard let self else { return nil }
            do {
                return try await reachable(address, on: machine, for: tab)
            } catch RemoteError.notConnected {
                // Can happen at every launch, for a tab from the last one. An empty page is enough.
                return nil
            } catch {
                problem = error.localizedDescription
                return nil
            }
        }
    }

    /// The ports of this Mac that lead to a machine.
    var forwardedPorts: Set<Int> {
        remoteMachines.connections.values.reduce(into: []) { $0.formUnion($1.remote?.ports.localPorts ?? []) }
    }

    /// Disconnecting a machine closes its ports here. The pages that are open in tabs get theirs back
    /// with the next connection, or not even Reload would find the server again.
    func reopenPorts(of id: Machine.ID) {
        for tab in workspace.allWorktrees.filter({ $0.path.machineID == id }).flatMap(\.panes).flatMap(\.tabs) {
            guard case .web(let url) = tab.content, webPages.page(for: tab.id, url: url) != nil, let address = LoopbackAddress(url) else { continue }
            Task {
                guard let reachable = try? await reachable(address, on: id, for: tab.id) else { return }
                webPages.moved(tab.id, url: url, to: reachable)
            }
        }
    }

    /// Runs with every change of the workspace. A port closes with the last thing it was opened for.
    func closeUnusedPorts(webTabs: Set<Tab.ID>) {
        let machines = remoteMachines.connections.values.compactMap(\.remote)
        guard !machines.isEmpty else { return }
        let owners = webTabs.union(workspace.allSessionIDs).union(workspace.allWorktrees.map(\.id))
        for machine in machines { machine.ports.retain(only: owners) }
    }
}
