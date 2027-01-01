import AppKit
import ArchipelCore
import EditorUI
import Foundation
import Observation
import RemoteKit
import WebKit

/// The live page of each web tab. Kept outside the view, like `FileDocumentStore`, so switching
/// tabs doesn't reload the page and lose its history and scroll position.
///
/// Observed, so a tab's title appears when its page is created and not only once something else
/// redraws the tab bar.
@MainActor @Observable
final class WebPageStore {
    /// A server on another machine, which this Mac reaches at another address than the tab's.
    struct Server {
        let machine: Machine.ID
        /// The address to load. Makes the server reachable first.
        let reach: () async throws -> URL
    }

    /// Why the last load of a tab brought nothing. Not kept for links the user follows in the page.
    enum Failure: Equatable {
        /// Nobody listens there, or whoever does hung up.
        case noAnswer
        /// The port leads to this machine, and the tab is not one of its tabs.
        case leadsTo(Machine.ID, port: Int)
        case other(String)
    }

    private struct Entry {
        let url: URL
        let page: WebPage
        let dialogs: WebPageDialogs
        let server: Server?
        /// Where the tab's address was last reached.
        var address: URL?
        var failure: Failure?
        /// The page has shown something.
        var isShown = false
        var isFinding = false

        /// A link of the page, as the tab's own address is written. The page of a server on another
        /// machine is reached at a port of this Mac, which means nothing in that machine's project.
        func tabAddress(of link: URL) -> URL {
            guard server != nil, let address else { return link }
            return LoopbackAddress.destination(of: link, from: address, to: url) ?? link
        }
    }

    private var pages: [Tab.ID: Entry] = [:]
    /// The view each page on screen is in, by an id the view makes up. WebKit crashes when a second
    /// view takes a page the first one still has.
    private var hosts: [Tab.ID: UUID] = [:]
    /// The machine a port of this Mac leads to, if it does.
    @ObservationIgnored var machineBehind: (_ port: Int) -> Machine.ID? = { _ in nil }
    /// Opens a link that asks for a window of its own, given as an address the tab could have, or one
    /// that is for another app.
    @ObservationIgnored var openLink: (_ url: URL, _ tab: Tab.ID) -> Void = { _, _ in }
    /// The window that has the tab on screen, if one does.
    @ObservationIgnored var windowShowing: (_ tab: Tab.ID) -> NSWindow? = { _ in nil }

    /// Creates and starts loading the tab's page unless it has one for that URL. The model calls
    /// this when a web tab comes on screen, so the view's `page(for:url:)` only has to look it up:
    /// creating it there would change what other views observe while they are being updated.
    /// A preview tab can be reused for another URL, which then gets a fresh page.
    ///
    /// `machine` is the one whose project the tab belongs to, and `websites` holds the cookies and
    /// storage of its pages. A machine's own can't be the ones for this Mac: its pages have the host
    /// `localhost` as well, cookies ignore the port, and the machine would be sent the ones of every
    /// server the user runs here.
    func open(_ tab: Tab.ID, url: URL, of machine: Machine.ID? = nil, websites: WKWebsiteDataStore = .default(), server: Server? = nil) {
        if let entry = pages[tab], entry.url == url { return }
        var configuration = WebPage.Configuration()
        configuration.websiteDataStore = websites
        let dialogs = WebPageDialogs { [weak self] in self?.windowShowing(tab) }
        let decider = PageNavigation(machine: machine) { [weak self] in
            self?.machineBehind($0)
        } onOpening: {
            dialogs.pageOpens($0)
        } onNewWindow: { [weak self] in
            guard let self, let entry = pages[tab], entry.url == url else { return }
            openLink(entry.tabAddress(of: $0), tab)
        } onDownload: { [weak self] address, isFromUser in
            guard let self, let entry = pages[tab], entry.url == url else { return }
            if !entry.isShown {
                // The tab's own address is a download. Passing it to the browser here would download it
                // again at every launch, so the tab says what to do.
                pages[tab]?.failure = .other(String(localized: "This file can't be shown here. Open it in your browser to download it."))
            } else if isFromUser {
                // The browser saves it where the user expects it and shows the progress.
                NSWorkspace.shared.open(address)
            }
        } onRefusal: { [weak self] in
            // Not over a page that is there. A link of it just leads nowhere then.
            guard let self, let entry = pages[tab], entry.url == url, !entry.isShown else { return }
            pages[tab]?.failure = .leadsTo($0, port: $1)
        }
        let page = WebPage(configuration: configuration, navigationDecider: decider, dialogPresenter: dialogs)
        pages[tab] = Entry(url: url, page: page, dialogs: dialogs, server: server)
        load(tab, isReload: false)
    }

    func isHosted(_ tab: Tab.ID, elsewhereThan host: UUID) -> Bool { hosts[tab].map { $0 != host } ?? false }

    func host(_ tab: Tab.ID, in host: UUID) { hosts[tab] = host }

    func release(_ tab: Tab.ID, from host: UUID) {
        if hosts[tab] == host { hosts[tab] = nil }
    }

    /// Reloads the page, or tries its address again when it never got anywhere: WebKit has nothing
    /// to reload then.
    func reload(_ tab: Tab.ID) {
        pages[tab]?.dialogs.pageReloaded()
        load(tab, isReload: true)
    }

    /// The machine of the tab's server is connected, and may be reached at another port than before.
    /// A page that is there already stays as it is, wherever it has gone.
    func reconnected(_ tab: Tab.ID) {
        if pages[tab]?.server != nil { load(tab, isReload: false) }
    }

    func canGoBack(in tab: Tab.ID) -> Bool { pages[tab]?.page.backForwardList.backList.isEmpty == false }

    func canGoForward(in tab: Tab.ID) -> Bool { pages[tab]?.page.backForwardList.forwardList.isEmpty == false }

    func goBack(in tab: Tab.ID) {
        if let item = pages[tab]?.page.backForwardList.backList.last { go(to: item, in: tab) }
    }

    func goForward(in tab: Tab.ID) {
        if let item = pages[tab]?.page.backForwardList.forwardList.first { go(to: item, in: tab) }
    }

    private func go(to item: WebPage.BackForwardList.Item, in tab: Tab.ID) {
        guard let page = pages[tab]?.page else { return }
        Task { await follow(page.load(item), in: tab, of: page) }
    }

    private func load(_ tab: Tab.ID, isReload: Bool) {
        guard let page = pages[tab]?.page else { return }
        Task {
            guard let entry = pages[tab], entry.page === page else { return }
            let address: URL
            do {
                address = try await entry.server?.reach() ?? entry.url
            } catch {
                // It may have gone on to a site that doesn't need the machine.
                if isReload, entry.isShown { return await follow(page.reload(), in: tab, of: page) }
                if pages[tab]?.page === page { pages[tab]?.failure = .other(error.localizedDescription) }
                return
            }
            guard let old = pages[tab], old.page === page else { return }
            pages[tab]?.address = address
            let isMoved = old.address.map { $0.port != address.port } ?? true
            let target = LoopbackAddress.destination(of: old.isShown ? page.url : nil, from: old.address, to: address)
            if !old.isShown || isMoved, let target {
                // One that is still on its way only has to wait.
                if !isReload, !isMoved, page.isLoading { return }
                await follow(page.load(URLRequest(url: target)), in: tab, of: page)
            } else if isReload || old.failure != nil {
                await follow(page.reload(), in: tab, of: page)
            }
        }
    }

    /// The failure of the last try stays until something is there to take its place.
    private func follow(_ navigation: some AsyncSequence<WebPage.NavigationEvent, any Error>, in tab: Tab.ID, of page: WebPage) async {
        do {
            for try await event in navigation where event == .committed {
                guard pages[tab]?.page === page else { return }
                pages[tab]?.isShown = true
                pages[tab]?.failure = nil
                return
            }
        } catch WebPage.NavigationError.failedProvisionalNavigation(let error) {
            guard pages[tab]?.page === page else { return }
            let error = error as NSError
            switch (error.domain, error.code) {
            // Stopped by the user, or another load took over.
            case (NSURLErrorDomain, NSURLErrorCancelled), (WKErrorDomain, _), ("WebKitErrorDomain", _): break
            case (NSURLErrorDomain, NSURLErrorCannotConnectToHost), (NSURLErrorDomain, NSURLErrorNetworkConnectionLost), (NSURLErrorDomain, NSURLErrorTimedOut):
                pages[tab]?.failure = .noAnswer
            default: pages[tab]?.failure = .other(error.localizedDescription)
            }
        } catch {}
    }

    /// The tab's page if it has one for that URL. Never creates one, so a view body can call it.
    func page(for tab: Tab.ID, url: URL) -> WebPage? {
        guard let entry = pages[tab], entry.url == url else { return nil }
        return entry.page
    }

    /// Whatever page the tab shows right now, for commands that act on the focused tab.
    func page(for tab: Tab.ID) -> WebPage? {
        pages[tab]?.page
    }

    /// The machine the tab's page comes from, while there is nothing of it to see.
    func machineAwaited(by tab: Tab.ID) -> Machine.ID? {
        guard let entry = pages[tab], entry.failure != nil || !entry.isShown else { return nil }
        return entry.server?.machine
    }

    func failure(of tab: Tab.ID) -> Failure? { pages[tab]?.failure }

    /// Whether the page has shown anything yet.
    func isShown(_ tab: Tab.ID) -> Bool { pages[tab]?.isShown == true }

    // MARK: Find

    func isFinding(in tab: Tab.ID) -> Bool { pages[tab]?.isFinding == true }

    func setFinding(_ isFinding: Bool, in tab: Tab.ID) {
        guard let entry = pages[tab], entry.isFinding != isFinding else { return }
        pages[tab]?.isFinding = isFinding
    }

    /// The page's own title once it has loaded one.
    func title(for tab: Tab.ID) -> String? {
        guard let title = pages[tab]?.page.title, !title.isEmpty else { return nil }
        return title
    }

    /// Drops the pages of tabs that are gone or no longer show a web page. A page keeps playing
    /// media and running scripts for as long as it is held.
    func retain(only tabs: Set<Tab.ID>) {
        close(Set(pages.keys).subtracting(tabs))
    }

    func close(_ tabs: Set<Tab.ID>) {
        for id in tabs {
            pages[id]?.page.stopLoading()
            pages[id] = nil
        }
    }
}

#if DEBUG
extension WebPageStore {
    /// A tab whose first load failed, without asking the network.
    func showFailureForPreview(_ failure: Failure, in tab: Tab.ID, url: URL) {
        pages[tab] = Entry(url: url, page: WebPage(), dialogs: WebPageDialogs { nil }, server: nil, failure: failure)
    }
}
#endif

/// Keeps a page away from ports that lead to a machine other than its own. The address says
/// `localhost` either way, so the machine would get the cookies meant for a server here. A link in a
/// local terminal can lead there, and so can a redirect of any site.
///
/// Also handles links that ask for a window of their own, links for other apps and downloads. WebKit
/// does nothing with those itself.
private struct PageNavigation: WebPage.NavigationDeciding {
    /// When the user last followed a link whose response is not here yet. A response doesn't say which
    /// navigation it belongs to.
    var clickedAt: TimeInterval?
    /// Where the tab itself last went, to tell its response from those of the frames in its page.
    var openedAddress: String?
    let machine: Machine.ID?
    let machineBehind: (Int) -> Machine.ID?
    /// The tab itself goes to an address, not just a frame of its page.
    let onOpening: (URL) -> Void
    let onNewWindow: (URL) -> Void
    /// `isFromUser` is true for a link the user clicked.
    let onDownload: (URL, _ isFromUser: Bool) -> Void
    let onRefusal: (Machine.ID, _ port: Int) -> Void

    mutating func decidePolicy(for action: WebPage.NavigationAction, preferences: inout WebPage.NavigationPreferences) async -> WKNavigationActionPolicy {
        if let port = action.request.url.flatMap(LoopbackAddress.init)?.port, let owner = machineBehind(port), owner != machine {
            if action.target?.isMainFrame == true { onRefusal(owner, port) }
            return .cancel
        }
        guard let url = action.request.url else { return .allow }
        let isWeb = Self.isWeb(url)
        if PreviewLinkPolicy.pageAction(for: url) != .load {
            if Self.isFromUser(action) { onNewWindow(url) }
            return .cancel
        }
        // Only web addresses: a `blob:` or `data:` one means nothing to another app.
        if isWeb, action.shouldPerformDownload {
            if Self.isFromUser(action) { onDownload(url, true) }
            return .cancel
        }
        if action.target?.isMainFrame == true {
            onOpening(url)
            openedAddress = Self.address(of: url)
            if Self.isFromUser(action) { clickedAt = ProcessInfo.processInfo.systemUptime }
        }
        guard action.target == nil, isWeb else { return .allow }
        if Self.isFromUser(action) { onNewWindow(url) }
        return .cancel
    }

    mutating func decidePolicy(for response: WebPage.NavigationResponse) async -> WKNavigationResponsePolicy {
        guard let url = response.response.url, Self.address(of: url) == openedAddress else { return .allow }
        // After that long the user doesn't expect a download from the click any more.
        let isFromUser = clickedAt.map { ProcessInfo.processInfo.systemUptime - $0 < 30 } ?? false
        clickedAt = nil
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        let isAttachment = disposition?.lowercased().hasPrefix("attachment") == true
        guard !response.canShowMimeType || isAttachment, Self.isWeb(url) else { return .allow }
        onDownload(url, isFromUser)
        return .cancel
    }

    /// Without the fragment, which a server never sees, and the scheme, which WebKit can upgrade to HTTPS.
    private static func address(of url: URL) -> String? {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: true)
        parts?.fragment = nil
        parts?.scheme = nil
        return parts?.string
    }

    private static func isWeb(_ url: URL) -> Bool { ["http", "https"].contains(url.scheme?.lowercased()) }

    /// A page can click its own links as often as it likes, and each would open another tab or
    /// browser window. WebKit names the mouse button for a real click only; Return on a link or a
    /// script behind a button follows an event the user made a moment ago.
    private static func isFromUser(_ action: WebPage.NavigationAction) -> Bool {
        if action.buttonNumber > 0 { return true }
        guard let event = NSApp.currentEvent, [.keyDown, .keyUp, .leftMouseDown, .leftMouseUp].contains(event.type) else { return false }
        return ProcessInfo.processInfo.systemUptime - event.timestamp < 1
    }
}
