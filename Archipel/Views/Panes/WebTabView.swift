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

/// The page, or why a page of a server on another machine isn't there.
private struct WebTabContent: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    let page: WebPage
    let tabID: ArchipelCore.Tab.ID
    let url: URL
    /// Why there is no connection. Stays while the next try runs, or the tab would switch back and
    /// forth with every one.
    @State private var reason: String?

    var body: some View {
        let awaited = model.webPages.machineAwaited(by: tabID)
        let phase = awaited.map(model.remoteMachines.phase(of:))
        Group {
            if let obstacle = obstacle(awaited: awaited) {
                WebTabNotice(obstacle: obstacle) { model.webPages.reload(tabID) }
            } else if let awaited, !isConnected(awaited) {
                RemoteSessionPlaceholder(machineName: name(of: awaited), failure: reason) {
                    guard let machine = model.remoteMachines.machine(awaited) else { return }
                    reason = nil
                    window.connect(to: machine)
                }
                .background(.background)
            } else {
                WebView(page)
                    .webViewBackForwardNavigationGestures(.enabled)
            }
        }
        .onChange(of: phase, initial: true) {
            switch phase {
            case .waiting(_, let error), .failed(let error): reason = error.localizedDescription
            case .idle: reason = String(localized: "Connect to load the page.")
            case .connected, nil: reason = nil
            case .connecting, .installing: break
            }
        }
    }

    /// Everything but a missing connection, which has a button of its own.
    private func obstacle(awaited: Machine.ID?) -> WebTabObstacle? {
        let failure = model.webPages.failure(of: tabID)
        if case .leadsTo(let machine, let port)? = failure { return .leadsElsewhere(port: port, machine: name(of: machine)) }
        // A page of this Mac fails as it always did.
        guard let awaited else { return nil }
        guard model.settings.remoteMachinesEnabled else { return .failed(String(localized: "Remote Machines is turned off in Settings.")) }
        guard model.remoteMachines.machine(awaited) != nil else {
            return .failed(String(localized: "The machine of this project is no longer in Settings."))
        }
        guard isConnected(awaited) else { return nil }
        return switch failure {
        case .noAnswer?: .noAnswer(port: LoopbackAddress(url)?.port ?? 0, machine: name(of: awaited))
        case .other(let message)?: .failed(message)
        case .leadsTo?, nil: nil
        }
    }

    private func isConnected(_ machine: Machine.ID) -> Bool { model.remoteMachines.connections[machine]?.system != nil }

    private func name(of machine: Machine.ID) -> String {
        model.remoteMachines.machine(machine)?.name ?? String(localized: "The machine")
    }
}

/// Why a web tab shows no page although nothing is wrong with the connection.
private enum WebTabObstacle: Equatable {
    case noAnswer(port: Int, machine: String)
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
        case .noAnswer(let port, let machine): String(localized: "Nothing answers on port \(String(port)) of \(machine)")
        case .leadsElsewhere(let port, let machine): String(localized: "Port \(String(port)) leads to \(machine) right now")
        case .failed: String(localized: "The page can't be opened")
        }
    }

    private var explanation: String {
        switch obstacle {
        case .noAnswer: String(localized: "Start the server there, then try again.")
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

#Preview("Not connected") {
    VStack(spacing: 0) {
        RemoteSessionPlaceholder(machineName: "studio") {}
        Divider()
        RemoteSessionPlaceholder(machineName: "studio", failure: String(localized: "Connect to load the page.")) {}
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
            Button("Back", systemImage: "chevron.backward") {
                if let item = page.backForwardList.backList.last { model.webPages.go(to: item, in: tabID) }
            }
            .disabled(page.backForwardList.backList.isEmpty)
            .help("Back")

            Button("Forward", systemImage: "chevron.forward") {
                if let item = page.backForwardList.forwardList.first { model.webPages.go(to: item, in: tabID) }
            }
            .disabled(page.backForwardList.forwardList.isEmpty)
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
            if page.isLoading {
                ProgressView(value: page.estimatedProgress)
                    .progressViewStyle(.linear)
                    .controlSize(.mini)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : Motion.hover, value: page.isLoading)
    }
}
