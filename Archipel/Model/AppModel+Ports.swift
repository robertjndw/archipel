import AppKit
import ArchipelCore
import EditorUI
import Foundation
import RemoteKit
import WebKit

/// Pages of servers on other machines. `localhost` in a project on a machine means that machine, in
/// a terminal's text as well as in the address of a web tab, which is saved the way it is there.
/// Only on the way to a browser does it become a port of this Mac.
extension AppModel {
    /// Where the session's program can be asked about, while its machine is connected.
    func remotePlace(of id: Session.ID) -> DevServerMonitor.Remote? {
        guard let state = remote(of: id), state.stage == .shown, let session = workspace.session(id: id)?.remoteID,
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

    /// Creates the page of a web tab, if it has none for that address. All pages in a project on a
    /// machine share what is kept for that machine, whichever site they are on: its terminals can
    /// name any site, and that one can lead to the machine's ports.
    func openWebPage(_ url: URL, in tab: Tab.ID) {
        guard webPages.page(for: tab, url: url) == nil else { return }
        let worktree = workspace.worktree(containingTab: tab)
        guard let machine = worktree?.path.machineID else { return webPages.open(tab, url: url) }
        let server = serverAddress(url, in: worktree?.id).map { address, _ in
            WebPageStore.Server(machine: machine) { [weak self] in
                guard let self else { throw RemoteError.notConnected }
                return try await reachable(address, on: machine, for: tab)
            }
        }
        // One that was removed must not get a new place on disk.
        let websites: WKWebsiteDataStore = remoteMachines.machine(machine) == nil ? .nonPersistent() : WKWebsiteDataStore(forIdentifier: machine)
        webPages.open(tab, url: url, of: machine, websites: websites, server: server)
    }

    /// A link of a page that asks for a window of its own.
    func openLink(_ url: URL, fromWebTab tab: Tab.ID) {
        switch PreviewLinkPolicy.pageAction(for: url) {
        case .load: break
        case .system(let url):
            NSWorkspace.shared.open(url)
            return
        case .confirm(let url):
            ExternalLinkConfirmation.open(url, root: workspace.worktree(containingTab: tab)?.path, source: .page)
            return
        }
        let worktree = workspace.worktree(containingTab: tab)?.id
        // The new tab is a preview one, which would take the place of the page it was opened from.
        if settings.webLinkDestination == .archipel { pin(tab: tab) }
        openWebLink(url, in: worktree, window: worktree.flatMap { workspace.window(holding: $0)?.id })
    }

    /// The window with the web tab on screen, if one has it.
    func windowShowing(webTab tab: Tab.ID) -> NSWindow? {
        guard let worktree = workspace.worktree(containingTab: tab), worktree.panes.contains(where: { $0.selectedTab?.id == tab }) else { return nil }
        return workspace.window(holding: worktree.id).flatMap { window(id: $0.id) }?.nsWindow
    }

    /// The ports of this Mac that lead to a machine.
    var forwardedPorts: Set<Int> {
        remoteMachines.connections.values.reduce(into: []) { $0.formUnion($1.remote?.ports.localPorts ?? []) }
    }

    /// The machine that a port of this Mac leads to, if it does.
    func machineBehind(_ port: Int) -> Machine.ID? {
        remoteMachines.connections.first { $0.value.remote?.ports.localPorts.contains(port) == true }?.key
    }

    /// Cookies and storage of the pages of removed machines. WebKit only deletes them once the last
    /// page is gone, which is a moment after we let go of it. What is left after that is tried again
    /// at the next launch.
    func removeWebsitesOfRemovedMachines() {
        let removed = remoteMachines.machinesWithWebsitesToRemove
        guard !removed.isEmpty else { return }
        webPages.close(Set(webTabs { removed.contains($0) }.map(\.id)))
        Task {
            // WebKit crashes on the removal if nothing has started it yet, and any store does.
            _ = WKWebsiteDataStore.nonPersistent()
            for id in removed {
                for _ in 0..<20 where remoteMachines.machinesWithWebsitesToRemove.contains(id) {
                    if (try? await WKWebsiteDataStore.remove(forIdentifier: id)) != nil {
                        remoteMachines.removedWebsites(of: id)
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
        }
    }

    private func webTabs(on isWanted: (Machine.ID) -> Bool) -> [Tab] {
        workspace.allWorktrees.filter { $0.path.machineID.map(isWanted) == true }.flatMap(\.panes).flatMap(\.tabs).filter {
            if case .web = $0.content { true } else { false }
        }
    }

    /// Disconnecting a machine closes its ports here. The pages that are open in tabs get theirs back
    /// with the next connection, and those that waited for it are loaded.
    func reopenPorts(of id: Machine.ID) {
        for tab in webTabs(on: { $0 == id }) { webPages.reconnected(tab.id) }
    }

    /// Runs with every change of the workspace. A port closes with the last thing it was opened for.
    func closeUnusedPorts(webTabs: Set<Tab.ID>) {
        let machines = remoteMachines.connections.values.compactMap(\.remote)
        guard !machines.isEmpty else { return }
        let owners = webTabs.union(workspace.allSessionIDs).union(workspace.allWorktrees.map(\.id))
        for machine in machines { machine.ports.retain(only: owners) }
    }
}
