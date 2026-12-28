import AppKit
import ArchipelCore
import SwiftUI
import UISupport

/// Stands in for the panes while another window shows the selected worktree. A terminal is one view
/// and can only be in one window, so this offers to bring the worktree here or to go to the window
/// that has it.
struct OpenElsewhereView: View {
    @Environment(WindowModel.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let worktree: Worktree
    @State private var hasSettled = false

    var body: some View {
        WorktreeTraceView(worktree: worktree) {
            ContentUnavailableView {
                Label("Open in Another Window", systemImage: "macwindow.on.rectangle")
            } description: {
                Text(title)
            } actions: {
                VStack(spacing: 14) {
                    Button("Show Here") { window.showHere() }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .accessibilityIdentifier("openElsewhere.showHere")
                    Button("Go to Window") { window.goToWindow(showing: worktree.id) }
                        .buttonStyle(.link)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("openElsewhere.goToWindow")
                }
            }
            // Wait until the flying card is out of the way.
            .opacity(hasSettled || reduceMotion ? 1 : 0)
            .onAppear { withAnimation(Motion.crossfade.delay(0.12)) { hasSettled = true } }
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

/// A blurred picture of a worktree's panes in place of the panes themselves. Shown in the window
/// that lost the worktree, and in the new one until the flying card arrives.
struct WorktreeTraceView<Content: View>: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @Environment(\.colorScheme) private var colorScheme
    let worktree: Worktree
    @ViewBuilder var content: Content

    var body: some View {
        let surfaces = worktree.panes.map { pane in
            let session: Session.ID? = if case .session(let id)? = pane.selectedTab?.content { id } else { nil }
            return PaneSurface(target: SessionPeek.Target(worktreeID: worktree.id, sessionID: session), in: model)
        }
        // No text color is readable on both a white file and a black terminal. With both open, use
        // the window's own background and a much fainter picture.
        let isMixed = Set(surfaces.map { $0.colorScheme ?? colorScheme }).count > 1
        let surface = isMixed ? nil : surfaces.first
        // Same problem: a web page can have any background.
        let showsWebPage = worktree.panes.contains { if case .web? = $0.selectedTab?.content { true } else { false } }
        ZStack {
            surface?.color ?? Color(nsColor: .textBackgroundColor)
            if let trace = window.trace, trace.worktreeID == worktree.id {
                // In an overlay, since a scaledToFill image would make the card wider than its space.
                Color.clear
                    .overlay(alignment: .topLeading) {
                        Image(decorative: trace.image, scale: 1)
                            .resizable()
                            .scaledToFill()
                            .blur(radius: 14, opaque: true)
                    }
                    .clipped()
                    .opacity(isMixed || showsWebPage ? 0.2 : 0.7)
                    .allowsHitTesting(false)
            }
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // A dark terminal gives a dark card, even in a light window.
        .environment(\.colorScheme, surface?.colorScheme ?? colorScheme)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { window.contentCardFrame = $0 }
        .onDisappear { window.contentCardFrame = nil }
        .modifier(PaneCard(style: model.settings.paneStyle, isFirst: true, isLast: true, hasPlainInspector: hasPlainInspector))
        .ignoresSafeArea(.container, edges: .top)
        .background {
            Chrome.windowSurface
                .ignoresSafeArea(.container, edges: .top)
        }
    }

    private var hasPlainInspector: Bool {
        if #available(macOS 27.2, *) { false } else { window.showsInspector }
    }
}

extension WorktreeTraceView where Content == EmptyView {
    init(worktree: Worktree) {
        self.init(worktree: worktree) { EmptyView() }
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
