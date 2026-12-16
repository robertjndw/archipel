import AppKit
import ArchipelCore
import SwiftUI

/// Stands in for the panes while another window shows the selected worktree. A terminal is one view
/// and can only be in one window, so this offers to bring the worktree here or to go to the window
/// that has it.
struct OpenElsewhereView: View {
    @Environment(WindowModel.self) private var window
    let worktree: Worktree

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "macwindow.on.rectangle")
        } description: {
            Text("Open in another window")
        } actions: {
            Button("Show Here") { window.showHere() }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .accessibilityIdentifier("openElsewhere.showHere")
            Button("Go to Window") { window.goToWindowShowingSelection() }
                .buttonStyle(.glass)
                .untinted()
                .controlSize(.large)
                .accessibilityIdentifier("openElsewhere.goToWindow")
        }
        // ContentUnavailableView only takes its ideal height, so without this the status bar
        // ends up halfway up the window.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            Chrome.windowSurface
                .ignoresSafeArea(.container, edges: .top)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("openElsewhere")
        // Not a default-action shortcut: SwiftUI fires that for Return in any text field of the
        // window too, so renaming a row in the sidebar would pull the worktree over.
        .localEventMonitor(.keyDown, while: true) { event in
            guard Self.isPlainReturn(event), let nsWindow = window.nsWindow, event.window === nsWindow,
                  nsWindow.attachedSheet == nil, !window.isOverlayPresented,
                  !(nsWindow.firstResponder is NSText)
            else { return false }
            window.showHere()
            return true
        }
    }

    /// With the project, as in the window's title: on its own, every main checkout reads "main".
    private var title: String {
        let project = window.app.workspace.project(containingWorktree: worktree.id)?.name
        return [project, worktree.displayName].compactMap(\.self).joined(separator: " - ")
    }

    private static func isPlainReturn(_ event: NSEvent) -> Bool {
        // Return and the keypad's Enter.
        [36, 76].contains(event.keyCode) && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
    }
}

#if DEBUG
extension AppModel {
    /// The fixtures' selected worktree, taken by a second window, as the first window sees it.
    static func openElsewherePreview() -> AppModel {
        var workspace = PreviewFixtures.workspace
        let first = workspace.activeWindowID
        if let worktree = workspace.selectedWorktreeID { workspace.openWindow(worktree: worktree) }
        workspace.setActiveWindow(first)
        return AppModel(preview: workspace, activities: PreviewFixtures.activities)
    }
}

#Preview("Open Elsewhere") {
    WorktreeContentView()
        .previewEnvironment(AppModel.openElsewherePreview())
        .frame(width: 900, height: 500)
}

#Preview("Open Elsewhere, Dark") {
    WorktreeContentView()
        .previewEnvironment(AppModel.openElsewherePreview())
        .frame(width: 900, height: 500)
        .preferredColorScheme(.dark)
}
#endif
