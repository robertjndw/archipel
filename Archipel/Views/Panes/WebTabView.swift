import AppKit
import ArchipelCore
import RemoteKit
import SwiftUI
import UISupport
import WebKit

/// A web page in a tab, with back, forward and reload.
struct WebTabView: View {
    @Environment(AppModel.self) private var model
    let tabID: ArchipelCore.Tab.ID
    let url: URL

    var body: some View {
        if let page = model.webPages.page(for: tabID, url: url) {
            VStack(spacing: 0) {
                WebToolbar(page: page, tabID: tabID, fallbackURL: url)
                Divider()
                WebTabContent(page: page, tabID: tabID, url: url)
            }
            // A reused preview tab gets a new page; this swaps the WebView along with it.
            .id(ObjectIdentifier(page))
        } else {
            // The model opens the page when the tab comes on screen, so this is not normally seen.
            // Should a tab get here without one, it is opened after this update instead of during it.
            Color.clear
                // The tab is part of the id: two tabs on the same address can follow one another here.
                .task(id: "\(tabID)|\(url)") { model.openWebPage(url, in: tabID) }
        }
    }
}

/// The page, or why it isn't there.
private struct WebTabContent: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    let page: WebPage
    let tabID: ArchipelCore.Tab.ID
    let url: URL

    var body: some View {
        let awaited = model.webPages.machineAwaited(by: tabID)
        let machineAway = awaited.flatMap { isConnected($0) || leadsElsewhere ? nil : $0 }
        let obstacle = machineAway == nil ? obstacle(awaited: awaited) : nil
        ZStack {
            if machineAway == nil, obstacle == nil {
                WebPageHost(page: page, tabID: tabID)
                    .keepsHeldWidth(.leading)
            }
            // Above the page, and a sibling of it, so that they can fade out over it once it is there.
            ZStack {
                if let machineAway {
                    RemoteSessionPlaceholder(obstacle: model.obstacle(on: machineAway), machineName: name(of: machineAway)) {
                        guard let machine = model.remoteMachines.machine(machineAway) else { return }
                        // The tab says by itself how it went.
                        window.connect(to: machine, reportsFailure: false)
                    }
                    .background(.background)
                    .transition(.handOver)
                } else if let obstacle {
                    WebTabNotice(obstacle: obstacle) { model.webPages.reload(tabID) }
                        // Also when it comes on screen: the server may have started while another tab was in front.
                        .onChange(of: isServerAnnounced, initial: true) { _, isAnnounced in
                            if isAnnounced { model.webPages.reload(tabID) }
                        }
                        .transition(.handOver)
                }
            }
            .allowsHitTesting(machineAway != nil || obstacle != nil)
        }
    }

    private var leadsElsewhere: Bool {
        if case .leadsTo? = model.webPages.failure(of: tabID) { true } else { false }
    }

    /// Everything but a missing connection, which has a button of its own.
    private func obstacle(awaited: Machine.ID?) -> WebTabObstacle? {
        guard let failure = model.webPages.failure(of: tabID) else { return nil }
        if case .leadsTo(let machine, let port) = failure { return .leadsElsewhere(port: port, machine: name(of: machine)) }
        // A page of this Mac that is there stays, even when it could not be reloaded: one that
        // reloads itself once its server is back would never be seen again behind a notice.
        guard awaited != nil || !model.webPages.isShown(tabID) else { return nil }
        switch failure {
        case .noAnswer:
            guard let port = LoopbackAddress(url)?.port else {
                return .failed(String(localized: "\(url.host() ?? url.absoluteString) didn't answer."))
            }
            return .noAnswer(port: port, machine: awaited.map(name(of:)))
        case .other(let message): return .failed(message)
        case .leadsTo: return nil
        }
    }

    private var isServerAnnounced: Bool {
        guard let port = LoopbackAddress(url)?.port else { return false }
        return model.devServers.links.values.joined().contains { $0.port == port }
    }

    private func isConnected(_ machine: Machine.ID) -> Bool { model.remoteMachines.connections[machine]?.system != nil }

    private func name(of machine: Machine.ID) -> String {
        model.remoteMachines.machine(machine)?.name ?? String(localized: "The machine")
    }
}

/// The page itself. When the tab moves to another pane, that pane is drawn while the old one still
/// has the page, so it stays empty for the moment until the page is free.
private struct WebPageHost: View {
    @Environment(AppModel.self) private var model
    let page: WebPage
    let tabID: ArchipelCore.Tab.ID
    @State private var id = UUID()

    var body: some View {
        if model.webPages.isHosted(tabID, elsewhereThan: id) {
            Color.clear
        } else {
            WebView(page)
                .webViewBackForwardNavigationGestures(.enabled)
                .findNavigator(isPresented: Binding { model.webPages.isFinding(in: tabID) } set: { model.webPages.setFinding($0, in: tabID) })
                .background { WebPageHold(store: model.webPages, tabID: tabID, host: id) }
        }
    }
}

/// Marks the page as taken for as long as the web view next to it exists. onAppear and onDisappear
/// don't match that: in a pane that closes, the web view is still there after onDisappear.
private struct WebPageHold: NSViewRepresentable {
    let store: WebPageStore
    let tabID: ArchipelCore.Tab.ID
    let host: UUID

    func makeCoordinator() -> WebPageHold { self }

    func makeNSView(context: Context) -> NSView {
        store.host(tabID, in: host)
        return NSView()
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func dismantleNSView(_ view: NSView, coordinator: WebPageHold) {
        // The web view goes in the same pass, maybe after this one.
        DispatchQueue.main.async { coordinator.store.release(coordinator.tabID, from: coordinator.host) }
    }
}

/// Why a web tab shows no page although nothing is wrong with the connection to its machine.
private enum WebTabObstacle: Equatable {
    /// `machine` is nil for a server on this Mac.
    case noAnswer(port: Int, machine: String?)
    /// The address is one of this Mac, and its port leads to a machine for now.
    case leadsElsewhere(port: Int, machine: String)
    case failed(String)
}

private struct WebTabNotice: View {
    let obstacle: WebTabObstacle
    let tryAgain: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "network.slash")
        } description: {
            Text(explanation)
        } actions: {
            Button("Try Again", action: tryAgain)
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .accessibilityIdentifier("webTab.tryAgain")
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .accessibilityIdentifier("webTab.notice")
    }

    /// Ports as text, or they would get a thousands separator.
    private var title: String {
        switch obstacle {
        case .noAnswer(let port, let machine?): String(localized: "Nothing answers on port \(String(port)) of \(machine)")
        case .noAnswer(let port, nil): String(localized: "Nothing answers on port \(String(port))")
        case .leadsElsewhere(let port, let machine): String(localized: "Port \(String(port)) leads to \(machine) right now")
        case .failed: String(localized: "The page can't be opened")
        }
    }

    private var explanation: String {
        switch obstacle {
        case .noAnswer(_, _?): String(localized: "Start the server there, then try again.")
        case .noAnswer(_, nil): String(localized: "Start the server, then try again.")
        case .leadsElsewhere(_, let machine): String(localized: "This tab is for a server on this Mac. Open the one on \(machine) from its project.")
        case .failed(let message): message
        }
    }
}

#if DEBUG
private func previewNotices() -> some View {
    VStack(spacing: 0) {
        WebTabNotice(obstacle: .noAnswer(port: 5173, machine: "studio")) {}
        Divider()
        WebTabNotice(obstacle: .leadsElsewhere(port: 5173, machine: "studio")) {}
        Divider()
        WebTabNotice(obstacle: .failed(String(localized: "The machine of this project is no longer in Settings."))) {}
    }
    .frame(width: 600, height: 660)
}

#Preview("No page") { previewNotices() }

#Preview("No page, dark") { previewNotices().preferredColorScheme(.dark) }

private func previewTab(_ url: URL, failure: WebPageStore.Failure) -> some View {
    let model = AppModel.preview()
    let tab = UUID()
    model.webPages.showFailureForPreview(failure, in: tab, url: url)
    return WebTabView(tabID: tab, url: url)
        .previewEnvironment(model)
        .frame(width: 600, height: 320)
}

#Preview("Server Not Running Here") { previewTab(URL(string: "http://localhost:5173/")!, failure: .noAnswer) }

#Preview("Not connected") {
    VStack(spacing: 0) {
        RemoteSessionPlaceholder(obstacle: nil, machineName: "studio") {}
        Divider()
        RemoteSessionPlaceholder(obstacle: .needsConnecting(nil), machineName: "studio") {}
    }
    .frame(width: 600, height: 480)
    .background(.background)
}
#endif

private struct WebToolbar: View {
    @Environment(AppModel.self) private var model
    let page: WebPage
    let tabID: ArchipelCore.Tab.ID
    /// Shown until the page reports a URL of its own.
    let fallbackURL: URL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shownURL = page.url ?? fallbackURL
        HStack(spacing: 4) {
            Button("Back", systemImage: "chevron.backward") { model.webPages.goBack(in: tabID) }
                .disabled(!model.webPages.canGoBack(in: tabID))
                .help("Back")

            Button("Forward", systemImage: "chevron.forward") { model.webPages.goForward(in: tabID) }
                .disabled(!model.webPages.canGoForward(in: tabID))
                .help("Forward")

            // One button whose symbol is replaced, so the swap can animate instead of cutting.
            Button(
                page.isLoading ? "Stop" : "Reload",
                systemImage: page.isLoading ? "xmark" : "arrow.clockwise"
            ) {
                if page.isLoading { page.stopLoading() } else { model.webPages.reload(tabID) }
            }
            .contentTransition(.symbolEffect(.replace))
            .animation(reduceMotion ? nil : Motion.hover, value: page.isLoading)
            .help(page.isLoading ? "Stop Loading" : "Reload")

            Text(shownURL.absoluteString)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)

            Button("Open in Browser", systemImage: "safari") {
                // What the page reports is an address of this Mac already.
                if let url = page.url { NSWorkspace.shared.open(url) } else { model.openInBrowser(fallbackURL, in: model.workspace.worktree(containingTab: tabID)?.id, for: tabID) }
            }
                .help("Open in Browser")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .overlay(alignment: .bottom) {
            WebLoadingBar(page: page)
        }
    }
}

/// How far the page has loaded. It waits a moment before it shows, so a server on this Mac that
/// answers at once brings no flash, and stays a moment at the end, so the last step can be seen.
private struct WebLoadingBar: View {
    let page: WebPage
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isShown = false

    private static let hold = Duration.milliseconds(150)

    var body: some View {
        ZStack {
            if isShown {
                ProgressView(value: page.estimatedProgress)
                    .progressViewStyle(.linear)
                    .controlSize(.mini)
                    .transition(reduceMotion ? .crossfade : .opacity)
            }
        }
        .animation(reduceMotion ? nil : Motion.hover, value: isShown)
        .task(id: page.isLoading) {
            let isLoading = page.isLoading
            guard isLoading != isShown, (try? await Task.sleep(for: Self.hold)) != nil else { return }
            isShown = isLoading
        }
    }
}
