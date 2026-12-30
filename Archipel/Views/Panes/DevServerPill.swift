import AppKit
import ArchipelCore
import SwiftUI

/// Sits on a session's tab while a server it started is listening, and opens
/// it like a web link from the terminal (⌥-click flips that). With several
/// servers the newest wins; the rest are in the context menu.
struct DevServerPill: View {
    @Environment(AppModel.self) private var model
    /// Oldest first, never empty.
    let links: [DevServerLink]
    /// The one whose server it is.
    let sessionID: Session.ID
    /// Only the globe, for a tab without room for the port.
    var isCompact = false

    var body: some View {
        if let link = links.last {
            Button {
                open(link, alternate: NSEvent.modifierFlags.contains(.option))
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "globe")
                        .imageScale(.small)
                    if !isCompact {
                        Text(verbatim: link.label)
                            .monospacedDigit()
                    }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.tint)
                .padding(.horizontal, isCompact ? 3 : 6)
                .padding(.vertical, 2)
                .background(.tint.opacity(0.14), in: .capsule)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("Open \(link.openURL.absoluteString)")
            .accessibilityLabel("Open \(link.openURL.absoluteString)")
            .contextMenu {
                ForEach(links.reversed(), id: \.port) { link in
                    Button("Open \(link.openURL.absoluteString)", systemImage: "globe") {
                        open(link)
                    }
                }
                Divider()
                Button(
                    model.settings.webLinkDestination == .archipel ? "Open in Browser" : "Open in Archipel",
                    systemImage: model.settings.webLinkDestination == .archipel ? "safari" : "macwindow"
                ) {
                    open(link, alternate: true)
                }
                Button("Copy URL", systemImage: "document.on.document") {
                    model.copyWebAddress(link.openURL, in: worktreeID, for: sessionID)
                }
            }
        }
    }

    private var worktreeID: Worktree.ID? { model.workspace.worktree(containing: sessionID)?.id }

    private func open(_ link: DevServerLink, alternate: Bool = false) {
        model.openWebLink(link.openURL, alternate: alternate, in: worktreeID, from: sessionID)
    }
}

/// The servers in the menu of their session's tab, which has them at any width. A view of its own, so
/// the tab bar does not follow the servers of every tab.
struct DevServerMenuItems: View {
    @Environment(AppModel.self) private var model
    let sessionID: Session.ID

    var body: some View {
        if let links = model.devServers.links[sessionID], !links.isEmpty {
            Divider()
            ForEach(links.reversed(), id: \.port) { link in
                Button("Open \(link.openURL.absoluteString)", systemImage: "globe") {
                    model.openWebLink(link.openURL, in: model.workspace.worktree(containing: sessionID)?.id, from: sessionID)
                }
            }
        }
    }
}

#if DEBUG
private func previewPills() -> some View {
    let vite = DevServerLink(url: URL(string: "http://localhost:5173/")!)!
    let api = DevServerLink(url: URL(string: "http://0.0.0.0:8080")!)!
    return HStack(spacing: 12) {
        DevServerPill(links: [vite], sessionID: Session.ID())
        // Several servers: the newest is shown, the rest are in the context menu.
        DevServerPill(links: [vite, api], sessionID: Session.ID())
        DevServerPill(links: [vite], sessionID: Session.ID(), isCompact: true)
    }
    .padding()
    .environment(AppModel.preview())
}

#Preview {
    VStack(spacing: 0) {
        previewPills()
        previewPills()
            .background(.background)
            .environment(\.colorScheme, .dark)
    }
}
#endif
