import AppKit
import SwiftUI

/// The app-wide Settings window. Per-project options live in the project's own settings sheet.
struct SettingsView: View {
    enum Pane: String {
        case general, appearance, notifications, agents, mcp, orchestrator, worktrees, about
    }

    // HIG: reopen on the pane that was used last.
    @AppStorage(SettingsView.selectedPaneKey) private var pane: Pane = .general
    @Environment(AppModel.self) private var model

    var body: some View {
        TabView(selection: $pane) {
            Tab("General", systemImage: "gearshape", value: .general) { GeneralSettingsView() }
            Tab("Appearance", systemImage: "paintbrush", value: .appearance) { AppearanceSettingsView() }
            Tab("Notifications", systemImage: "bell.badge", value: .notifications) { NotificationSettingsView() }
            Tab("Agents", systemImage: "sparkles", value: .agents) {
                // A list beside a form has no natural height, so it gets a fixed one, and the
                // form scrolls inside it.
                AgentSettingsView().frame(height: min(560, Self.maxPaneHeight))
            }
            Tab("MCP Servers", systemImage: "server.rack", value: .mcp) {
                MCPSettingsView().frame(maxHeight: min(620, Self.maxPaneHeight))
            }
            Tab("Orchestrator", systemImage: OrchestratorTab.symbolName, value: .orchestrator) {
                // One section per agent that can chat, so the pane scrolls when there are several.
                OrchestratorSettingsView().frame(maxHeight: min(620, Self.maxPaneHeight))
            }
            Tab("Worktrees", systemImage: "arrow.triangle.branch", value: .worktrees) { WorktreeSettingsView() }
            Tab("About", systemImage: "info.circle", value: .about) { AboutSettingsView() }
        }
        // Sized to the selected tab, as system settings windows are, instead of scrolling a short form.
        // Appearance is taller than a laptop screen though, and a window that runs off the bottom
        // cannot be scrolled, so past the screen's height the form scrolls after all.
        .frame(maxHeight: Self.maxPaneHeight)
        .fixedSize(horizontal: false, vertical: true)
        // Agents is a list beside a form and needs the room. The other panes are single forms.
        .frame(width: pane == .agents ? 720 : 640)
        // The window keeps its top edge when a taller pane is chosen, so on a small screen its
        // lower rows could end up under the Dock, where they cannot be reached or scrolled to.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { note in
            guard let window = note.object as? NSWindow, window.identifier?.rawValue == Self.windowIdentifier else { return }
            Self.keepOnScreen(window)
        }
        // Here and not on the main window, which may be closed while Settings is open.
        .onChange(of: model.settings.appearance) { model.applyAppearance() }
        .onChange(of: model.settings.appIcon) { AppIconChanger.apply(model.settings.appIcon) }
        .onChange(of: model.settings.showsDockBadge) { model.refreshDockBadge() }
    }

    private static let selectedPaneKey = "settings.selectedPane"
    /// What SwiftUI names the window of a `Settings` scene.
    private static let windowIdentifier = "com_apple_SwiftUI_Settings_window"

    /// Moves the window up by as much as it hangs below the screen's usable area, but never so
    /// far that its title bar leaves the top.
    private static func keepOnScreen(_ window: NSWindow) {
        guard let visible = window.screen?.visibleFrame else { return }
        let frame = window.frame
        guard frame.minY < visible.minY else { return }
        let y = min(visible.minY, visible.maxY - frame.height)
        guard y > frame.minY else { return }
        window.setFrameOrigin(NSPoint(x: frame.minX, y: y))
    }

    /// Room for the title bar and the tab toolbar above the pane.
    private static var maxPaneHeight: CGFloat {
        (NSScreen.main?.visibleFrame.height ?? 800) - 100
    }

    /// Makes the Settings window show `pane`, whether it is opened next or open already: it reads
    /// its selection from the defaults.
    static func select(_ pane: Pane) {
        UserDefaults.standard.set(pane.rawValue, forKey: selectedPaneKey)
    }
}

#if DEBUG
#Preview("Window") {
    SettingsView()
        .environment(AppModel.preview())
        .environment(Updater())
}

#Preview("Window, dark") {
    SettingsView()
        .environment(AppModel.preview())
        .environment(Updater())
        .preferredColorScheme(.dark)
}
#endif
